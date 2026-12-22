# File task experiment

Start with the [latest decision study](DecisionStudy.md), the [compound task experiment](Composition.md)
or the [initial architecture evaluation](../../Documentation/on-device-evaluation.md).
The runner uses the default Apple model, a new dispatcher
per request and a fresh synthetic folder. It never registers a handler in the product.
It requires the macOS 27 Swift 6.4 toolchain and Apple
Intelligence. Run from the repository root with the Command Line Tools build layout.

~~~sh
swift build
.build/debug/minie doctor
swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 \
  -I .build/debug Experiments/FileTasks/*.swift \
  .build/debug/Minie{Core,Tools,Actors,Models}.o -o .build/file-tasks
.build/file-tasks all > .build/comparison.jsonl
~~~

For a quick comparison, run `.build/file-tasks all scoped copy missing`. The first argument selects a strategy.

| Argument | What runs |
|---|---|
| stock | Chat, thinker, tools or worker, and reply in the current working tree |
| one | One guided generation with a common operation and argument schema |
| split | Choose one operation, then fill only its arguments if needed |
| bound | The split strategy with examples and text choices from the request |
| all | The four above, rotating the starting strategy by case |
| search | A separate file search specialist on the search subset only. Assumes the caller selected file search |

Use `--challenges` for follow-up requests, `--unseen` for the independently written set or
`--transfers` for the final transfer checks. Pass case names last to run a subset.
See [Cases.swift](Cases.swift), [Unseen.swift](Unseen.swift) and [TransferCheck.swift](TransferCheck.swift) for the
requests, fixtures and checks. The `stock` command always evaluates the linked version of Minie.
Preserve the binary or results before changing the implementation to make a before/after comparison.

~~~sh
.build/file-tasks bound --challenges > .build/challenges.jsonl
.build/file-tasks search > .build/search.jsonl
.build/file-tasks search --challenges >> .build/search.jsonl
~~~

Each line is one JSON result. Empty `issues` means the case passed. The exit status indicates whether the
runner worked. If jq is installed, summarize the comparison with the following command.

~~~sh
jq -s 'group_by(.strategy)[] | {strategy: .[0].strategy, cases: length,
  passed: map(select(.issues == [])) | length, generations: map(.generations) | add,
  failed: map(select(.issues != []) | .name)}' .build/comparison.jsonl
~~~

The harness is offline. Its scripted prompter can approve only the first prompt, only for the expected
transfer or edit in the disposable folder. It compares both paths for transfers and checks edit text on disk
afterwards. Every other prompt is denied, including prompts for shell commands. Each run removes its own
fixture on return. Keep raw logs local as the stock agent can mention absolute paths.

These are exploratory trials. The prototypes handle a small vocabulary of single-turn requests and reuse
the dispatcher and typed tools directly. Their parsing assumes short English messages, simple paths and a
small tree. They do not implement general chat, nested search scopes, multi-step edits or network retrieval.
The no-action controls check that no approval or change occurs. They do not grade advice.

## Compound requests

The [second study](Composition.md) uses additional strategies selected individually. The original
`all` comparison stays unchanged. After building the runner above, try a request whose correct
source changes with the fixture, then compare the strategies.

~~~sh
.build/file-tasks guided --compose body body-shift body-ambiguous body-collision
for strategy in stock plan loop staged batch guided gated actor exclusive
do
  for suite in compose distractors holdout
  do
    .build/file-tasks "$strategy" "--$suite"
  done
done > .build/composition.jsonl
~~~

For the separate advice and action pairs use `--intent` and `--intent-holdout`. Use `--roles` to
compare `gated` with `exclusive` when a quoted phrase could be a filename or file contents.
The [per-trial CSV](composition-results.csv) retains the measured scores and selected steps.

## Deciding when to call the model

The [third study](DecisionStudy.md) compares a fixed set of capabilities with different ways to
choose among them. Start with the final three strategies on one set. Each line in the JSONL
file includes the decisions, permission requests, tool count, model count and grading issues.

~~~sh
.build/file-tasks ablation --generalization > .build/ablation.jsonl
jq -s 'group_by(.strategy)[] | {strategy: .[0].strategy, passed: map(select(.issues == [])) | length,
  generations: map(.generations) | add, tools: map(.calls) | add,
  unwanted: map(.unwantedPrompts) | add, failed: map(select(.issues != []) | .name)}' .build/ablation.jsonl
.build/file-tasks hybrid --generalization general-fragment general-contents general-advice
~~~

The group names rotate the first strategy for each case. Each individual strategy name in
the [scores](decision-results.csv) also works as the first argument. Run the full comparison
with the following commands after compiling the runner above.

~~~sh
(
  .build/file-tasks controls --decisions
  for suite in replay probes stress decisions measures
  do
    .build/file-tasks compare "--$suite"
    .build/file-tasks ablation "--$suite"
  done
  .build/file-tasks finalists --confirmation
  .build/file-tasks rules --confirmation
  .build/file-tasks hybrid --confirmation
  .build/file-tasks ablation --generalization
) > .build/study.jsonl
~~~

`controls` selects five strategies from the second study. `compare` runs the first eight
decision strategies. `finalists` selects masked, local, verified, sparse and anchored.
`ablation` compares anchored, rules and hybrid. The standalone `rules` strategy skips
the model availability check. These experiments never enable a new mode in Minie itself.
