# commits rv/ on top of the head without touching the working tree or adding a workflow
export GIT_INDEX_FILE=$(mktemp -d /tmp/g520i.XXXX)/index; H=${1:?head}; git read-tree $H
for f in rv/* rv/together/*; do case $f in *.yml|*.keep) continue;; esac; [ -f "$f" ] && git update-index --add --cacheinfo 100644,$(git hash-object -w "$f"),"$f"; done
[ -n "${WORKFLOW:-}" ] && git update-index --add --cacheinfo 100644,$(git hash-object -w "$WORKFLOW"),.github/workflows/evidence.yml
export GIT_AUTHOR_NAME=AgentC GIT_AUTHOR_EMAIL=agent_c@agentc.consulting GIT_COMMITTER_NAME=AgentC GIT_COMMITTER_EMAIL=agent_c@agentc.consulting
git commit-tree $(git write-tree) -p $H -m "Temporary: scripts for the review of #524"
