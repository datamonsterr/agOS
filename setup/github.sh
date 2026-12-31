#!/usr/bin/env bash
# The settings of the GitHub repository that the workflows and the releases rely on.
#   setup/github.sh --check   prints every wrong one, and changes nothing
#   setup/github.sh           sets them. Needs admin rights, and Nix to make the key that signs releases
set -euo pipefail
cd "$(dirname "$0")/.."
repo=repos/${GH_REPO:-datamonsterr/agOS}
# 15368 is GitHub Actions. Without it, everybody with a token could report a green "ci".
ruleset='{
  "name": "main", "target": "branch", "enforcement": "active",
  "conditions": {"ref_name": {"include": ["~DEFAULT_BRANCH"], "exclude": []}},
  "rules": [
    {"type": "deletion"}, {"type": "non_fast_forward"},
    {"type": "pull_request", "parameters": {"required_approving_review_count": 0, "dismiss_stale_reviews_on_push": false,
      "require_code_owner_review": false, "require_last_push_approval": false, "required_review_thread_resolution": false,
      "allowed_merge_methods": ["squash", "rebase"]}},
    {"type": "required_status_checks", "parameters": {"strict_required_status_checks_policy": true,
      "required_status_checks": [{"context": "ci", "integration_id": 15368}]}}
  ]
}'
if [[ ${1:-} != --check ]]; then
  set -x
  gh api -X PUT "$repo/actions/permissions/workflow" -f default_workflow_permissions=read -F can_approve_pull_request_reviews=true
  gh api -X PATCH "$repo" -F allow_merge_commit=false -F allow_squash_merge=true -f squash_merge_commit_title=PR_TITLE \
    -f squash_merge_commit_message=PR_BODY -F delete_branch_on_merge=true --silent
  gh api "$repo/pages" --silent 2>/dev/null || gh api -X POST "$repo/pages" -f build_type=workflow --silent
  gh api -X PUT "$repo/immutable-releases"
  id=$(gh api "$repo/rulesets" --jq '.[] | select(.name == "main").id')
  if [[ -n $id ]]; then gh api -X PUT "$repo/rulesets/$id" --input - --silent <<<"$ruleset"; else gh api -X POST "$repo/rulesets" --input - --silent <<<"$ruleset"; fi
  # Only the workflows of main can use the key. It goes right into the secret: nobody ever sees it. When
  # it is lost, delete the secret, run this again, and give each machine one "agos apply" by hand.
  gh api -X PUT "$repo/environments/release" --input - --silent <<<'{"deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}'
  gh api "$repo/environments/release/deployment-branch-policies" --jq '.branch_policies[].name' | grep -qx main ||
    gh api -X POST "$repo/environments/release/deployment-branch-policies" -f name=main --silent
  if ! gh secret list --repo "${repo#repos/}" --env release --json name --jq '.[].name' | grep -qx AGOS_RELEASE_KEY; then
    nix --extra-experimental-features nix-command key generate-secret --key-name agos-1 |
      tee >(nix --extra-experimental-features nix-command key convert-secret-to-public >nix/release.pub) |
      gh secret set AGOS_RELEASE_KEY --repo "${repo#repos/}" --env release
  fi
  { set +x; } 2>/dev/null
fi
wrong=0
want() { # NAME PATH JQ-CONDITION
  gh api "$repo$2" 2>/dev/null | jq -e "$3" >/dev/null 2>&1 || { echo "wrong: $1"; wrong=1; }
}
want "workflows may open pull requests" /actions/permissions/workflow '.can_approve_pull_request_reviews and .default_workflow_permissions == "read"'
want "the title of a pull request becomes the commit" "" '.squash_merge_commit_title == "PR_TITLE" and (.allow_merge_commit | not)'
want "the docs page comes from a workflow" /pages '.build_type == "workflow"'
want "a release cannot change later" /immutable-releases '.enabled'
want "main needs a green ci on the newest main" /rules/branches/main 'any(.[]; .type == "required_status_checks" and .parameters.strict_required_status_checks_policy and any(.parameters.required_status_checks[]; .context == "ci" and .integration_id == 15368))'
want "there is a key that signs releases" /environments/release/secrets 'any(.secrets[]; .name == "AGOS_RELEASE_KEY")'
want "only main can use that key" /environments/release/deployment-branch-policies '[.branch_policies[].name] == ["main"]'
exit "$wrong"
