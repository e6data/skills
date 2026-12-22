# e6data-invpc

A skill for coding agents (Claude Code, Codex, Cursor, GitHub Copilot, Gemini CLI and others) that answers
questions about running e6data In Your VPC on AWS (EKS) or Azure (AKS), from e6data's public docs at
[docs.e6data.com](https://docs.e6data.com/platform/deploy/in-vpc-options), and writes install automation
(Terraform, Bicep, CloudFormation, Pulumi, bash, Helm, GitOps and more) from them.

## Install

```bash
npx skills add e6data/skills --skill e6data-invpc
```

Optional, for faster and more complete answers: connect the e6data docs search tool. In Claude Code:

```bash
claude mcp add --transport http e6data-docs https://docs.e6data.com/mcp
```

## Ask it, for example

- Which hostnames and ports must my firewall allow for e6data on Azure?
- How many IP addresses does e6data need in my AWS subnets for a medium cluster?
- What can e6data access in my account?
- What happens to my queries if e6data's control plane is down?
- Write Terraform for the AWS install into my existing VPC.

## What it does and doesn't do

- It only reads the public e6data docs. It never changes your cloud account or cluster.
- Generated scripts and infrastructure code are a starting point: review them and run them in a test account first.
  The answer says which parts follow the documented, tested install steps and which are a translation.
- To check that your cluster is ready, use the `e6data-preflight` skill.
- For anything the docs don't cover, ask your e6data contact.
