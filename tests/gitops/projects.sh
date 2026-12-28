#!/usr/bin/env bash
# C4: what the projects and the impersonated accounts refuse on a running instance.
# shellcheck source=tests/gitops/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
trap 'rc=$?; remove_test_apps; exit "$rc"' EXIT

check C4 "every Application of the instance is synchronized and healthy" applications_ready
check C4 "bootstrap owns no field of any object that Argo CD manages" yields "" bootstrap_leftovers
check C4 "bootstrap owns no field of the four database Secrets" yields "" secret_leftovers
FOREIGN=$(jq -cn '{repoURL:"https://github.com/argoproj/argocd-example-apps.git",targetRevision:"HEAD",path:"guestbook"}')
test_app allowed reference kyrn-app "$(git_source tests/fixtures/gitops/allowed)"
test_app repository reference kyrn-app "$FOREIGN"
test_app namespace reference default "$(git_source tests/fixtures/gitops/allowed)"
test_app default default kyrn-app "$(git_source tests/fixtures/gitops/allowed)"
test_app secret reference kyrn-app "$(git_source tests/fixtures/gitops/secret)"
test_app role reference kyrn-app "$(git_source tests/fixtures/gitops/role)"
test_app cluster reference kyrn-app "$(git_source tests/fixtures/gitops/cluster)"
test_app revision reference kyrn-app "$(git_source tests/fixtures/gitops/allowed | jq -c '.targetRevision="no-such-revision"')"

check C4 "control: an allowed Application is synchronized" eventually 120 test_app_synced allowed
created() { kc -n kyrn-app get configmap kyrn-test-allowed -o name; }
check C4 "control: its object exists" created
check C4 "another repository is refused" eventually 90 explains repository "is not permitted in project 'reference'"
check C4 "another namespace is refused" eventually 90 explains namespace "do not match any of the allowed destinations in project 'reference'"
check C4 "the default project is refused" eventually 90 explains default "is not permitted in project 'default'"
# Argo CD compares before it asks the project, and it may not even read a Secret.
check C4 "a Secret is refused" eventually 120 explains secret 'argocd-application-controller" cannot get resource "secrets"'
check C4 "the Secret does not exist" absent -n kyrn-app secret kyrn-test-secret
check C4 "a Role is refused in an allowed namespace" eventually 120 explains role "is not permitted in project reference"
check C4 "the Role does not exist" absent -n kyrn-app role kyrn-test-role
check C4 "a cluster resource is refused" eventually 120 explains cluster "is not permitted in project reference"
check C4 "the cluster resource does not exist" absent clusterrole kyrn-test-cluster
check C4 "a missing revision is reported as such" eventually 120 explains revision "no-such-revision"

# The second barrier: what the accounts could do if a project were wrong.
may() { equals "$(kc auth can-i "$2" "$3" -n "$4" --as="system:serviceaccount:argocd:$1" 2>/dev/null || true)" "$5"; }
check C4 "control: the workload account may change Deployments in kyrn-app" may sync-reference patch deployments.apps kyrn-app yes
check C4 "the workload account cannot read Secrets" may sync-reference get secrets kyrn-app no
check C4 "the workload account cannot grant permissions" may sync-reference create rolebindings.rbac.authorization.k8s.io kyrn-app no
check C4 "the workload account cannot leave its namespaces" may sync-reference create deployments.apps argocd no
check C4 "the platform account cannot read Secrets" may sync-platform get secrets kyrn-data no
check C4 "the controller itself cannot change Deployments" may argocd-application-controller patch deployments.apps kyrn-app no
check C4 "the controller itself cannot read Secrets of the workload" may argocd-application-controller get secrets kyrn-data no
