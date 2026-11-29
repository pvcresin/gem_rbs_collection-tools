export const meta = {
  name: 'gem-rbs-steep',
  description: 'Make verify pass (Steep on the gem lib, exists, suite type errors) by fixing or loosening the RBS, recording the rest in accepted.yml',
  phases: [{ title: 'Steep' }],
}

// args: { tools, items: [{ gem, ver, ns, workdir, worktree, test_cmd?, notes? }] }
// One agent per gem. The RBS is already written and reviewed; this pass
// makes `gem-types verify` pass without lowering the quality more than
// needed. Nothing is committed.
const T = args.tools
const RESULT = {
  type: 'object',
  properties: {
    gem: { type: 'string' },
    verify: { type: 'string', description: 'final verify outcome line(s)' },
    fixed: { type: 'array', items: { type: 'string' }, description: 'RBS changes where the RBS was wrong or too narrow' },
    loosened: { type: 'array', items: { type: 'string' }, description: 'RBS loosened to match the implementation shape, with what it now admits' },
    accepted: { type: 'array', items: { type: 'string' }, description: 'accepted.yml entries: section, key/match, category, reason' },
    message_changes: { type: 'string' },
    doubts: { type: 'string' },
  },
  required: ['gem', 'verify', 'fixed', 'loosened', 'accepted', 'message_changes', 'doubts'],
}

const sigdir = x => `${x.worktree}/gems/${x.gem}/${x.ver}`

const prompt = x => `The RBS for the Ruby gem "${x.gem}" in ${sigdir(x)}/ is written and reviewed for ruby/gem_rbs_collection. Make \`${T}/exe/gem-types verify --workdir ${x.workdir} --sig ${sigdir(x)}\` pass (it ends without "VERIFY FAILED"), keeping the types as precise as the rules below allow. Read ${T}/.claude/skills/gem-rbs-collection/SKILL.md (section "Making verify pass") first.

Gem source: ${x.workdir}/repo/lib. Use the env in ${x.workdir}/gem-types.json for hand-run Ruby. Never execute anything from gem_rbs_collection's gems/ other than bin/test. Do not commit or push.

Triage every finding verify prints, each one on its own:
1. Steep "where code and signatures disagree" (and "could not check"):
   a. The RBS is wrong or narrower than what the code really accepts/returns in normal use: fix the RBS.
   b. The RBS is deliberately stricter than the implementation's parameter shape (the def takes **opts or *args but only some keys/arities are meaningful; an optional parameter whose default only raises): loosen the RBS to the implementation's shape (e.g. add **untyped, make the parameter optional), and add a one-line RBS comment saying what is really valid. Prefer the smallest loosening; keep everything else precise.
   c. Steep cannot type the gem's own code (a local variable inferred from a literal such as [:multi] -> Array[Symbol], an unguarded nil from Regexp#match, Array(x), map(&:sym), super inside define_method, instance_variable_get, ...): do NOT change the RBS for it (changing the RBS cannot fix local inference, and untyped would only hide checks from users). Add an entry to ${x.workdir}/accepted.yml under steep: with key (the method key exactly as verify prints it), kind, and a reason naming the construct and file:line.
   d. A dependency's or stdlib's RBS is the cause (e.g. Forwardable's def_instance_delegators wanting an interned while the gem passes self): accepted.yml with reason starting "dependency RBS:"; do not work around it here.
2. Type errors from the checked test suite: a test that passes a wrong value on purpose and expects an exception, or a test double/stub (verify marks "test double"): accepted.yml under type_errors: with match (the "[Key] ErrorKind" part) and the reason (test file:line). A real value the RBS rejects: fix the RBS.
3. exists problems that are real but unhookable (method_missing, a file \`require "<gem>"\` does not load): accepted.yml under exists: with match and reason; a declaration of something that does not exist: remove it.
accepted.yml format (YAML; every reason at least a sentence):
steep:
  - key: "Foo::Bar#baz"
    kind: ArgumentTypeMismatch
    reason: "gem code: result = [:multi] (lib/foo.rb:12) is inferred as Array[Symbol], so result << [...] fails"
type_errors:
  - match: "[Foo.baz] ArgumentTypeError"
    reason: "negative test: test/foo_test.rb:40 passes 42 and expects TypeError"
exists:
  - match: "Foo.tilt"
    reason: "handled by method_missing (lib/foo.rb:8)"

After changing the RBS: run bin/test gems/${x.gem}/${x.ver} (from ${x.worktree}), bundle exec rubocop gems/${x.gem}, ${T}/exe/gem-types lint --workdir ${x.workdir} --sig ${sigdir(x)}, and rerun verify until it passes. If a changed method's runtime check matters, rerun ${T}/exe/gem-types live with the call-every-method script in ${x.workdir}/scripts if there is one.

Then update ${x.workdir}/commit-message.txt (the PR description, plain ASCII, lines up to 72 columns): fix numbers verify changed; if you loosened something, say so where that method is described; in ## Verification add one bullet in this form (adapt the counts and examples):
"- Type-checked the gem's lib/ with Steep against these signatures: the N remaining diagnostics are in the gem's own code (e.g. <construct>), not mismatches with the signatures."
Leave out the bullet's "remaining" clause if nothing is accepted. Run ${T}/exe/gem-types msg-check --workdir ${x.workdir} --sig ${sigdir(x)} --msg ${x.workdir}/commit-message.txt until it reports no ERROR.${x.notes ? `

Notes: ${x.notes}` : ''}`

return await parallel(args.items.map(x => () =>
  agent(prompt(x), { label: `steep:${x.gem}`, phase: 'Steep', schema: RESULT })))
