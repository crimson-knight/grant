# commits rv/ and the workflow on top of the head without touching the working tree
export GIT_INDEX_FILE=$(mktemp -d /tmp/g520i.XXXX)/index; H=cbea9895ab8152e15c5d203c0afd10c67b52cb19; git read-tree $H
for f in rv/*; do [ -f "$f" ] && git update-index --add --cacheinfo 100644,$(git hash-object -w "$f"),"$f"; done
git update-index --add --cacheinfo 100644,$(git hash-object -w rv/evidence-524.yml),.github/workflows/evidence-524.yml
export GIT_AUTHOR_NAME=AgentC GIT_AUTHOR_EMAIL=agent_c@agentc.consulting GIT_COMMITTER_NAME=AgentC GIT_COMMITTER_EMAIL=agent_c@agentc.consulting
git commit-tree $(git write-tree) -p $H -m "Temporary: scripts for the review of #524"
