use flowkit_core::*;
use serde::Deserialize;
use serde_json::Value;
use std::collections::HashMap;

#[derive(Deserialize)]
struct Vectors {
    format: String,
    cases: Vec<Case>,
}
#[derive(Deserialize)]
struct Case {
    id: String,
    kind: String,
    input: Option<Value>,
    definition: Option<FlowDefinition>,
    state: Option<FlowState>,
    command: Option<FlowCommand>,
    context: Option<ContextVector>,
    expect: Value,
    altered: Option<Value>,
}
#[derive(Deserialize, Default)]
struct ContextVector {
    subject: Option<JsonObject>,
    facts: Option<JsonObject>,
    actor: Option<Actor>,
    guards: Option<HashMap<String, bool>>,
    policies: Option<HashMap<String, bool>>,
}

fn context(vector: Option<ContextVector>) -> EvaluationContext {
    let source = vector.unwrap_or_default();
    let mut result = EvaluationContext {
        subject: source.subject.unwrap_or_default(),
        facts: source.facts.unwrap_or_default(),
        actor: source.actor,
        ..Default::default()
    };
    for (name, value) in source.guards.unwrap_or_default() {
        result.guards.insert(name, Box::new(move |_| value));
    }
    for (name, value) in source.policies.unwrap_or_default() {
        result.policies.insert(name, Box::new(move |_| value));
    }
    result
}

#[test]
fn shared_kernel_vectors_and_negative_controls() {
    let raw = std::fs::read_to_string(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../test/conformance/fixtures/kernel-vectors.json"
    ))
    .unwrap();
    let vectors: Vectors = serde_json::from_str(&raw).unwrap();
    assert_eq!(vectors.format, "flowkit.kernel-vector/v1");
    assert!(!vectors.cases.is_empty());
    for case in vectors.cases {
        let actual = match case.kind.as_str() {
            "canonical-json" => Value::String(canonicalize_json(&case.input.unwrap()).unwrap()),
            "snapshot-hash" => Value::String(snapshot_hash(&case.input.unwrap()).unwrap()),
            "snapshot-tamper" => {
                let expected_hash = snapshot_hash(&case.input.unwrap()).unwrap();
                Value::Bool(verify_snapshot(&case.altered.unwrap(), &expected_hash).is_ok())
            }
            "initial-state" => {
                serde_json::to_value(build_initial_state(&case.definition.unwrap()).unwrap())
                    .unwrap()
            }
            "transition" => match transition(
                &case.definition.unwrap(),
                &case.state.unwrap(),
                &case.command.unwrap(),
                &context(case.context),
            ) {
                Ok(outcome) => {
                    let mut value = serde_json::to_value(outcome).unwrap();
                    value
                        .as_object_mut()
                        .unwrap()
                        .insert("ok".into(), Value::Bool(true));
                    value
                }
                Err(error) => serde_json::json!({"ok": false, "error": error.name()}),
            },
            other => panic!("{}: unsupported vector kind {}", case.id, other),
        };
        assert_eq!(actual, case.expect, "vector {}", case.id);
    }
}

#[test]
fn altered_expected_outcome_is_rejected_by_the_same_runner() {
    let raw = std::fs::read_to_string(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../test/conformance/fixtures/kernel-vectors.json"
    ))
    .unwrap();
    let vectors: Vectors = serde_json::from_str(&raw).unwrap();
    let case = vectors
        .cases
        .into_iter()
        .find(|case| case.id == "legal-submit")
        .unwrap();
    let actual = transition(
        &case.definition.unwrap(),
        &case.state.unwrap(),
        &case.command.unwrap(),
        &context(case.context),
    )
    .unwrap();
    let mut actual = serde_json::to_value(actual).unwrap();
    actual
        .as_object_mut()
        .unwrap()
        .insert("ok".into(), Value::Bool(true));
    assert_eq!(
        actual, case.expect,
        "positive control must match the shared expectation"
    );
    let mut altered = case.expect;
    altered["state"]["stage"] = Value::String("tampered".into());
    assert!(
        std::panic::catch_unwind(|| assert_eq!(actual, altered)).is_err(),
        "same assertion must reject altered expectation"
    );
}
