# e6data skills

> This repository is generated from e6data's internal repository and updated automatically. Pull requests here
> can't be merged; to suggest a change, open an issue.

[Agent Skills](https://agentskills.io) from e6data for coding agents such as Claude Code, Codex, Cursor,
GitHub Copilot and Gemini CLI. A skill tells the agent how to run a task end to end and explain the result.

<!-- SKILLS-TABLE:START -->
| Skill | What it does |
|---|---|
| [`e6data-invpc`](e6data-invpc/) | Answer questions about running e6data In Your VPC (In-VPC, also called CloudPrem or BYOC) on AWS (EKS) or Azure (AKS), from e6data's public documentation, and write install automation from it. |
| [`e6data-preflight`](e6data-preflight/) | Run e6data's preflight checks on a customer's own EKS (AWS) or AKS (Azure) cluster and explain the results. |
<!-- SKILLS-TABLE:END -->

## Install

You need [Node.js](https://nodejs.org) (for `npx`) and a coding agent.

```bash
npx skills add e6data/skills --skill e6data-preflight
```

Each skill installs the same way: `npx skills add e6data/skills --skill <skill>`, with a skill name from the table.

It detects the agents on your machine and asks which ones to install the skill to. Add `-g` to install it for
all your projects instead of the current one.

Then ask your agent, for example:

> Run the e6data preflight on my EKS cluster `prod-eks` in `us-east-1`. e6data isn't installed yet.

The skill updates itself before each run (`npx skills update e6data-preflight -y`), so you always run the
newest checks.

## Without a coding agent

The skill's scripts run on their own:

```bash
git clone https://github.com/e6data/skills
cd skills/e6data-preflight
./preflight.sh help
```

Or use the container image `public.ecr.aws/e6data/e6-preflight:latest`, which has every tool included. See
[`e6data-preflight/README.md`](e6data-preflight/README.md) for both, and for running the checks inside your
cluster.

## Safety

The checks read your cluster and cloud account; they don't change them. The exceptions (optional modes that
start one short-lived test pod, and the Laminar check's test files in the workspace storage) are listed in [`e6data-preflight/SKILL.md`](e6data-preflight/SKILL.md), and the agent asks
before using them. Your cloud login stays on your machine: the skill never needs your passwords, keys or tokens.
