use std::sync::Arc;

use jj_lib::commit::Commit as JjCommit;
use jj_lib::hex_util::encode_reverse_hex;
use jj_lib::index::ResolvedChangeTargets;
use jj_lib::object_id::ObjectId;
use jj_lib::repo::{ReadonlyRepo, Repo as _};

use super::super::Repo;
use super::super::immutability::Immutability;
use super::super::support::{block_on_result, short_change_id, short_commit_id};
use super::CommitRefIndex;
use super::co_authors::{co_authors, commit_author};
use crate::types::*;

/// Data a graph load computes once for a whole page, so each row does not compute it again.
#[derive(Default)]
pub(crate) struct ChangeInfoContext<'a> {
    pub ref_index: Option<&'a CommitRefIndex>,
    pub is_empty: Option<bool>,
}

impl Repo {
    #[cfg_attr(feature = "hotpath", hotpath::measure(impl_type = "Repo"))]
    pub(crate) fn commit_to_change_info(
        &self,
        repo: &Arc<ReadonlyRepo>,
        commit: &JjCommit,
        immutability: &Immutability<'_>,
        context: ChangeInfoContext<'_>,
    ) -> JayResult<ChangeInfo> {
        let change_id = short_change_id(&**repo, commit);
        let refs = match context.ref_index {
            Some(index) => index.refs_for(commit.id()),
            None => self.commit_ref_index(repo).refs_for(commit.id()),
        };
        let has_conflict = commit.has_conflict();
        let is_empty = context
            .is_empty
            .unwrap_or_else(|| self.commit_emptiness.is_empty(repo, commit));
        let versions = Self::change_versions(repo, commit)?;
        let is_hidden = !versions
            .as_ref()
            .is_some_and(|versions| versions.has_visible(commit.id()));
        // Mutations follow a hidden commit to its visible successor, so one started from a hidden row would change another row.
        let is_immutable = is_hidden || immutability.is_immutable(commit.id());
        let has_immutable_parent = commit
            .parent_ids()
            .first()
            .is_some_and(|parent| immutability.is_immutable(parent));
        let has_children = !repo.view().heads().contains(commit.id());
        let discardable_working_copy = refs.is_working_copy
            && is_empty
            && commit.description().is_empty()
            && refs.bookmarks.is_empty()
            && refs.tags.is_empty()
            && refs.workspaces.is_empty()
            && !has_children
            && !refs.has_remote_ref;
        let new_change = NewChangeEligibility {
            on_top: !is_hidden && !discardable_working_copy,
            before: !is_immutable,
            after: !is_hidden && has_children && !immutability.has_immutable_child(commit.id()),
        };
        Ok(ChangeInfo {
            change_id,
            commit_id: short_commit_id(&**repo, commit),
            description: commit.description().to_owned(),
            author: commit_author(commit.author()),
            co_authors: co_authors(commit),
            committed_at_millis: commit_author(commit.committer()).timestamp_millis,
            parents: commit.parent_ids().iter().map(|id| id.hex()).collect(),
            bookmarks: refs.bookmarks,
            tags: refs.tags,
            workspaces: refs.workspaces,
            is_working_copy: refs.is_working_copy,
            has_conflict,
            is_empty,
            is_immutable,
            is_divergent: versions.is_some_and(|versions| versions.is_divergent()),
            is_hidden,
            has_immutable_parent,
            new_change,
        })
    }

    // A revset can hide every other version, including the one that saved local edits during Update Workspace.
    pub(crate) fn is_divergent(repo: &ReadonlyRepo, commit: &JjCommit) -> JayResult<bool> {
        Ok(Self::change_versions(repo, commit)?.is_some_and(|versions| versions.is_divergent()))
    }

    fn change_versions(
        repo: &ReadonlyRepo,
        commit: &JjCommit,
    ) -> JayResult<Option<ResolvedChangeTargets>> {
        block_on_result(
            "resolve change versions",
            repo.resolve_change_id(commit.change_id()),
        )
    }

    pub(crate) fn should_include_in_log(
        &self,
        repo: &Arc<ReadonlyRepo>,
        commit: &JjCommit,
    ) -> bool {
        let change_id = encode_reverse_hex(commit.change_id().as_bytes());
        let commit_id = commit.id().hex();
        let description = commit.description().trim();
        let has_bookmarks = self.commit_bookmarks(repo).contains(commit.id());
        let working_copy_commit_id = repo.view().get_wc_commit_id(self.workspace_name.as_ref());
        let is_working_copy = working_copy_commit_id.is_some_and(|id| id == commit.id());

        if !is_working_copy && description.is_empty() && !has_bookmarks {
            let all_zero_commit = commit_id.chars().all(|c| c == '0');
            let all_z_change = change_id.chars().all(|c| c == 'z');
            let no_parents = commit.parent_ids().is_empty();
            if all_zero_commit || all_z_change || no_parents {
                return false;
            }
        }

        true
    }
}

#[cfg(test)]
mod tests {
    use jj_lib::backend::CommitId;
    use jj_lib::op_store::RefTarget;
    use jj_test::{LinearFixture, run_jj_in};

    use super::*;

    fn commit_id(fixture: &LinearFixture, description: &str) -> CommitId {
        let revset = format!("description(substring:{description:?})");
        let output = run_jj_in(
            &fixture.path,
            &["log", "--no-graph", "-r", &revset, "-T", "commit_id"],
        );
        let hex = String::from_utf8(output.stdout).expect("utf-8 commit id");
        CommitId::try_from_hex(hex.trim()).expect("hex commit id")
    }

    #[test]
    fn a_conflicted_bookmark_that_repeats_a_commit_across_sides_is_listed_once() {
        let fixture = LinearFixture::build();
        let [repeated, base, other] = ["add hello", "initial", "add feature"]
            .map(|description| commit_id(&fixture, description));
        let repo = Repo::open(&fixture.path).expect("open repo");
        let target = RefTarget::from_vec(vec![
            Some(repeated.clone()),
            Some(base.clone()),
            Some(other),
            Some(base),
            Some(repeated.clone()),
        ]);
        {
            let _write = repo.write_guard().expect("write guard");
            repo.with_repo_transaction("conflict a bookmark", false, |_, repo_mut| {
                repo.set_bookmark_target(repo_mut, "split", target);
                Ok(())
            })
            .expect("write conflicted bookmark");
        }
        let repeated = repeated.hex();

        let graph = repo.log_graph("all()").expect("log graph");
        let graph_row = graph
            .iter()
            .find(|entry| entry.change.commit_id.id == repeated)
            .expect("graph row for the repeated commit");
        assert_eq!(graph_row.change.bookmarks, ["split"]);

        let log = repo.log("all()").expect("log");
        let log_row = log
            .iter()
            .find(|change| change.commit_id.id == repeated)
            .expect("log row for the repeated commit");
        assert_eq!(log_row.bookmarks, ["split"]);
    }
}
