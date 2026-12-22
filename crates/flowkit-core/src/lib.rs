//! Deterministic FlowKit kernel: flow definitions, transition evaluation,
//! canonical JSON, snapshot hashing and shared conformance vectors.
//!
//! The durable execution runtime lives in `flowkit-runtime`; see
//! `docs/durable-execution-rust.md` for a usage guide.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fmt;

pub type JsonObject = serde_json::Map<String, Value>;

fn deserialize_pending_role<'de, D>(deserializer: D) -> Result<Option<Option<String>>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Ok(Some(Option::<String>::deserialize(deserializer)?))
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TrackDef {
    pub initial: String,
    pub values: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ActionDef {
    pub to: String,
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub status: Option<String>,
    #[serde(
        rename = "pendingRole",
        default,
        deserialize_with = "deserialize_pending_role",
        skip_serializing_if = "Option::is_none"
    )]
    pub pending_role: Option<Option<String>>,
    #[serde(default)]
    pub tracks: HashMap<String, String>,
    #[serde(default)]
    pub guards: Vec<String>,
    #[serde(default)]
    pub policy: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
pub struct StageDef {
    #[serde(rename = "pendingRole", default)]
    pub pending_role: Option<String>,
    #[serde(rename = "final", default)]
    pub final_stage: bool,
    #[serde(default)]
    pub actions: HashMap<String, ActionDef>,
    #[serde(rename = "disabledGlobalActions", default)]
    pub disabled_global_actions: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct FlowDefinition {
    pub id: String,
    pub version: i64,
    pub roles: Vec<String>,
    #[serde(default)]
    pub tracks: HashMap<String, TrackDef>,
    #[serde(rename = "initialStage")]
    pub initial_stage: String,
    #[serde(rename = "initialStatus", default)]
    pub initial_status: Option<String>,
    #[serde(default)]
    pub actions: HashMap<String, ActionDef>,
    pub stages: HashMap<String, StageDef>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct FlowState {
    pub stage: String,
    pub status: String,
    #[serde(rename = "pendingRole")]
    pub pending_role: Option<String>,
    pub tracks: HashMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct FlowCommand {
    pub action: String,
    #[serde(rename = "actorId", default)]
    pub actor_id: Option<String>,
    #[serde(default)]
    pub comment: Option<String>,
    #[serde(default)]
    pub payload: Option<JsonObject>,
}

pub struct PredicateContext<'a> {
    pub definition: &'a FlowDefinition,
    pub state: &'a FlowState,
    pub command: &'a FlowCommand,
    pub subject: &'a JsonObject,
    pub facts: &'a JsonObject,
    pub actor: Option<&'a Actor>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Actor {
    pub id: String,
    pub roles: Vec<String>,
    #[serde(default)]
    pub organization_id: Option<String>,
}

pub type Predicate = Box<dyn for<'a> Fn(&PredicateContext<'a>) -> bool + Send + Sync>;
pub type GuardRegistry = HashMap<String, Predicate>;
pub type AuthorizationPolicyRegistry = HashMap<String, Predicate>;

#[derive(Default)]
pub struct EvaluationContext {
    pub subject: JsonObject,
    pub facts: JsonObject,
    pub actor: Option<Actor>,
    pub guards: GuardRegistry,
    pub policies: AuthorizationPolicyRegistry,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TransitionRecord {
    pub action: String,
    #[serde(rename = "fromStage")]
    pub from_stage: String,
    #[serde(rename = "nextStage")]
    pub next_stage: String,
    pub status: String,
    #[serde(rename = "pendingRole")]
    pub pending_role: Option<String>,
    #[serde(rename = "trackUpdates")]
    pub track_updates: HashMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TransitionOutcome {
    pub state: FlowState,
    pub transition: TransitionRecord,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KernelError {
    UnknownStage(String),
    UnknownTrack(String),
    InvalidTrackValue {
        track: String,
        value: String,
        allowed: Vec<String>,
    },
    InvalidTransition {
        stage: String,
        action: String,
        source_stages: Vec<String>,
    },
    MissingPolicy {
        policy: String,
        action: String,
    },
    MissingGuard {
        guard: String,
        action: String,
    },
    AuthorizationRejection {
        policy: String,
        action: String,
    },
    GuardRejection {
        guard: String,
        action: String,
    },
    SnapshotMismatch {
        expected: String,
        actual: String,
    },
    CanonicalJson(String),
}

impl KernelError {
    pub fn name(&self) -> &'static str {
        match self {
            Self::UnknownStage(_) => "UnknownStageError",
            Self::UnknownTrack(_) => "UnknownTrackError",
            Self::InvalidTrackValue { .. } => "InvalidTrackValueError",
            Self::InvalidTransition { .. } => "InvalidTransitionError",
            Self::MissingPolicy { .. } => "MissingPolicyError",
            Self::MissingGuard { .. } => "MissingGuardError",
            Self::AuthorizationRejection { .. } => "AuthorizationRejectionError",
            Self::GuardRejection { .. } => "GuardRejectionError",
            Self::SnapshotMismatch { .. } => "SnapshotMismatchError",
            Self::CanonicalJson(_) => "CanonicalJsonError",
        }
    }
}
impl fmt::Display for KernelError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.name())
    }
}
impl std::error::Error for KernelError {}

pub fn build_initial_state(definition: &FlowDefinition) -> Result<FlowState, KernelError> {
    build_initial_state_with(definition, None, None, None, HashMap::new())
}
pub fn build_initial_state_with(
    definition: &FlowDefinition,
    stage: Option<String>,
    status: Option<String>,
    pending_role: Option<Option<String>>,
    overrides: HashMap<String, String>,
) -> Result<FlowState, KernelError> {
    let stage_name = stage.unwrap_or_else(|| definition.initial_stage.clone());
    let stage_def = definition
        .stages
        .get(&stage_name)
        .ok_or_else(|| KernelError::UnknownStage(stage_name.clone()))?;
    let mut tracks = definition
        .tracks
        .iter()
        .map(|(k, v)| (k.clone(), v.initial.clone()))
        .collect::<HashMap<_, _>>();
    tracks.extend(overrides);
    validate_tracks(definition, &tracks)?;
    Ok(FlowState {
        stage: stage_name,
        status: status
            .or_else(|| definition.initial_status.clone())
            .unwrap_or_else(|| "pending".into()),
        pending_role: pending_role.unwrap_or_else(|| stage_def.pending_role.clone()),
        tracks,
    })
}

fn validate_tracks(
    definition: &FlowDefinition,
    tracks: &HashMap<String, String>,
) -> Result<(), KernelError> {
    for (name, value) in tracks {
        let track = definition
            .tracks
            .get(name)
            .ok_or_else(|| KernelError::UnknownTrack(name.clone()))?;
        if !track.values.contains(value) {
            return Err(KernelError::InvalidTrackValue {
                track: name.clone(),
                value: value.clone(),
                allowed: track.values.clone(),
            });
        }
    }
    Ok(())
}
fn action<'a>(
    definition: &'a FlowDefinition,
    stage: &str,
    name: &str,
) -> Result<Option<&'a ActionDef>, KernelError> {
    let s = definition
        .stages
        .get(stage)
        .ok_or_else(|| KernelError::UnknownStage(stage.into()))?;
    if s.final_stage {
        return Ok(None);
    }
    if let Some(a) = s.actions.get(name) {
        return Ok(Some(a));
    }
    if s.disabled_global_actions.iter().any(|x| x == name) {
        return Ok(None);
    }
    Ok(definition.actions.get(name))
}
fn source_stages(definition: &FlowDefinition, name: &str) -> Vec<String> {
    definition
        .stages
        .keys()
        .filter(|s| action(definition, s, name).ok().flatten().is_some())
        .cloned()
        .collect()
}

pub fn transition(
    definition: &FlowDefinition,
    state: &FlowState,
    command: &FlowCommand,
    context: &EvaluationContext,
) -> Result<TransitionOutcome, KernelError> {
    if !definition.stages.contains_key(&state.stage) {
        return Err(KernelError::UnknownStage(state.stage.clone()));
    }
    validate_tracks(definition, &state.tracks)?;
    let action_def = action(definition, &state.stage, &command.action)?.ok_or_else(|| {
        KernelError::InvalidTransition {
            stage: state.stage.clone(),
            action: command.action.clone(),
            source_stages: source_stages(definition, &command.action),
        }
    })?;
    let predicate = PredicateContext {
        definition,
        state,
        command,
        subject: &context.subject,
        facts: &context.facts,
        actor: context.actor.as_ref(),
    };
    if let Some(name) = &action_def.policy {
        let policy = context
            .policies
            .get(name)
            .ok_or_else(|| KernelError::MissingPolicy {
                policy: name.clone(),
                action: command.action.clone(),
            })?;
        if !policy(&predicate) {
            return Err(KernelError::AuthorizationRejection {
                policy: name.clone(),
                action: command.action.clone(),
            });
        }
    }
    for name in &action_def.guards {
        let guard = context
            .guards
            .get(name)
            .ok_or_else(|| KernelError::MissingGuard {
                guard: name.clone(),
                action: command.action.clone(),
            })?;
        if !guard(&predicate) {
            return Err(KernelError::GuardRejection {
                guard: name.clone(),
                action: command.action.clone(),
            });
        }
    }
    let next_def = definition
        .stages
        .get(&action_def.to)
        .ok_or_else(|| KernelError::UnknownStage(action_def.to.clone()))?;
    let track_updates = action_def.tracks.clone();
    let mut next_tracks = state.tracks.clone();
    next_tracks.extend(track_updates.clone());
    validate_tracks(definition, &next_tracks)?;
    let next_state = FlowState {
        stage: action_def.to.clone(),
        status: action_def
            .status
            .clone()
            .unwrap_or_else(|| state.status.clone()),
        pending_role: action_def
            .pending_role
            .clone()
            .unwrap_or_else(|| next_def.pending_role.clone()),
        tracks: next_tracks,
    };
    Ok(TransitionOutcome {
        state: next_state.clone(),
        transition: TransitionRecord {
            action: command.action.clone(),
            from_stage: state.stage.clone(),
            next_stage: next_state.stage,
            status: next_state.status,
            pending_role: next_state.pending_role,
            track_updates,
        },
    })
}

fn number_json(value: &serde_json::Number) -> Result<String, KernelError> {
    let n = value
        .as_f64()
        .ok_or_else(|| KernelError::CanonicalJson("invalid number".into()))?;
    if !n.is_finite() {
        return Err(KernelError::CanonicalJson(
            "Canonical JSON rejects non-finite numbers.".into(),
        ));
    }
    if n == 0.0 {
        return Ok("0".into());
    }
    let mut buffer = ryu::Buffer::new();
    let mut raw = buffer.format(n).to_owned();
    if raw.ends_with(".0") {
        raw.truncate(raw.len() - 2);
    }
    let abs = n.abs();
    if (1e-6..1e21).contains(&abs) {
        if raw.contains('e') || raw.contains('E') {
            return Ok(expand_exponent(&raw));
        }
        return Ok(raw);
    }
    let mut out = raw.replace('E', "e");
    if let Some(pos) = out.find('e') {
        let exponent = &out[pos + 1..];
        let exp = exponent.parse::<i32>().unwrap_or(0);
        if exp >= 0 {
            out.insert(pos + 1, '+');
        }
    }
    Ok(out)
}
fn expand_exponent(raw: &str) -> String {
    let negative = raw.starts_with('-');
    let unsigned = if negative { &raw[1..] } else { raw };
    let lower = unsigned.to_ascii_lowercase();
    let parts: Vec<_> = lower.split('e').collect();
    if parts.len() != 2 {
        return raw.into();
    }
    let mut digits = parts[0].replace('.', "");
    let exp: i32 = parts[1].parse().unwrap_or(0);
    let decimal = parts[0]
        .find('.')
        .map(|p| p as i32)
        .unwrap_or(parts[0].len() as i32);
    let point = decimal + exp;
    let result = if point <= 0 {
        format!("0.{}{}", "0".repeat((-point) as usize), digits)
    } else if point as usize >= digits.len() {
        digits.push_str(&"0".repeat(point as usize - digits.len()));
        digits
    } else {
        digits.insert(point as usize, '.');
        digits
    };
    if negative {
        format!("-{result}")
    } else {
        result
    }
}

pub fn canonicalize_json(value: &Value) -> Result<String, KernelError> {
    match value {
        Value::Null => Ok("null".into()),
        Value::Bool(v) => Ok(v.to_string()),
        Value::String(v) => {
            serde_json::to_string(v).map_err(|e| KernelError::CanonicalJson(e.to_string()))
        }
        Value::Number(v) => number_json(v),
        Value::Array(values) => Ok(format!(
            "[{}]",
            values
                .iter()
                .map(canonicalize_json)
                .collect::<Result<Vec<_>, _>>()?
                .join(",")
        )),
        Value::Object(object) => {
            let mut keys: Vec<_> = object.keys().collect();
            keys.sort_by(|a, b| a.encode_utf16().cmp(b.encode_utf16()));
            let mut fields = Vec::with_capacity(keys.len());
            for key in keys {
                fields.push(format!(
                    "{}:{}",
                    serde_json::to_string(key).unwrap(),
                    canonicalize_json(&object[key])?
                ));
            }
            Ok(format!("{{{}}}", fields.join(",")))
        }
    }
}
pub fn snapshot_hash(snapshot: &Value) -> Result<String, KernelError> {
    let canonical = canonicalize_json(snapshot)?;
    let digest = Sha256::digest(canonical.as_bytes());
    Ok(format!("sha256:{:x}", digest))
}
pub fn verify_snapshot(snapshot: &Value, expected: &str) -> Result<(), KernelError> {
    let actual = snapshot_hash(snapshot)?;
    if actual == expected {
        Ok(())
    } else {
        Err(KernelError::SnapshotMismatch {
            expected: expected.into(),
            actual,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn canonical_number_edges() {
        let v: Value =
            serde_json::from_str(r#"{"large":1e21,"fraction":1.5,"negativeZero":-0}"#).unwrap();
        assert_eq!(
            canonicalize_json(&v).unwrap(),
            r#"{"fraction":1.5,"large":1e+21,"negativeZero":0}"#
        );
    }
    #[test]
    fn altered_snapshot_is_rejected() {
        let v: Value = serde_json::json!({"a": 1});
        let hash = snapshot_hash(&v).unwrap();
        let altered = serde_json::json!({"a": 2});
        assert!(matches!(
            verify_snapshot(&altered, &hash),
            Err(KernelError::SnapshotMismatch { .. })
        ));
    }
    #[test]
    fn pending_role_null_clears_and_omission_inherits_after_roundtrip() {
        let omitted: ActionDef = serde_json::from_value(serde_json::json!({"to": "next"})).unwrap();
        let explicit_null: ActionDef =
            serde_json::from_value(serde_json::json!({"to": "next", "pendingRole": null})).unwrap();
        assert_eq!(omitted.pending_role, None);
        assert_eq!(explicit_null.pending_role, Some(None));
        assert!(!serde_json::to_value(&omitted)
            .unwrap()
            .as_object()
            .unwrap()
            .contains_key("pendingRole"));
        assert_eq!(
            serde_json::to_value(&explicit_null).unwrap()["pendingRole"],
            Value::Null
        );
    }
}
