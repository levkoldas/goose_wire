# Read describe-types JSON on stdin; positional arguments are the exported
# encoder operations, not the negative-test or canonical fixture callables.
first(.types[] | select(.origin == "external_count::Result" and .storage == "variable")) as $result |
{
  roots: ["external_count::Record", "external_count::Unsupported"],
  types: {
    "external_count::Record": {derive: ["serialize"]},
    "external_count::Unsupported": {derive: ["serialize"]}
  },
  backends: [{
    schema: "goose.goose_wire-backend/1",
    name: "count",
    compiler_commit: .compiler_commit,
    encoder: "external_count::Encoder",
    completion: $result.spelling,
    functions: ($ARGS.positional | map({key: ., value: ("external_count::" + .)}) | from_entries),
    capabilities: {model: [1, 7, 15, 26], formats: ["count"], directions: ["serialize"], profiles: ["events-v1"]},
    selection: {types: ["external_count::Record"], format: "count", direction: "serialize", profile: "events-v1"},
    ownership: {completion: "owned", input: "transient", transient: "call", owner: "caller"},
    chunks: "none",
    readable: false,
    canonical: null
  }]
}
