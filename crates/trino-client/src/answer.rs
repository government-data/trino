//! A statement's answer as its pages give it.

use serde::Deserialize;
use serde_json::Value;

use crate::TrinoError;

/// One page of a statement's answer: the fields the client reads, each as
/// Trino wrote it. Every other field is skipped unread: `stats`, whose
/// `rootStage` nests a deep plan's stages past serde_json's limit of 128
/// levels for a value read whole (2026-12-29: a deep map query's runs
/// failed as `trino_unavailable` and were repeated for 30 minutes),
/// `warnings`, `infoUri`…; serde_json skips a field without a depth limit.
#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Page {
    pub(crate) id: Option<Value>,
    pub(crate) next_uri: Option<Value>,
    pub(crate) columns: Option<Value>,
    pub(crate) data: Option<Value>,
    pub(crate) update_type: Option<Value>,
    pub(crate) update_count: Option<Value>,
    pub(crate) error: Option<Value>,
}

/// What `/v1/query/{id}` answers, of which only the state is read (the rest,
/// the query's whole plan and stages, is skipped as a page's `stats`).
#[derive(Debug, Default, Deserialize)]
pub(crate) struct QueryState {
    pub(crate) state: Option<Value>,
}

/// `body` read as `T`, or [`TrinoError::Unreadable`] saying why: a syntax
/// error or a too deep value in serde_json's words, which name a place in
/// the answer, never a value of it; an answer of another shape as that.
pub(crate) fn read<T: for<'de> Deserialize<'de>>(body: &[u8]) -> Result<T, TrinoError> {
    serde_json::from_slice(body).map_err(|e| {
        let why = match e.classify() {
            serde_json::error::Category::Data => format!(
                "not an answer of Trino's protocol at line {} column {}",
                e.line(),
                e.column()
            ),
            _ => e.to_string(),
        };
        TrinoError::Unreadable(why)
    })
}

/// A result column: its name and Trino's type (`bigint`, `varchar(3)`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Column {
    pub name: String,
    pub type_name: String,
}

/// What a statement answered.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Answer {
    /// Its query's id, once Trino gave it.
    pub query_id: Option<String>,
    /// `INSERT`, `DELETE`, `CREATE TABLE`, … for a statement that changes
    /// something; none for a query.
    pub update_type: Option<String>,
    /// The rows it changed, when Trino says.
    pub update_count: Option<u64>,
    pub columns: Vec<Column>,
    pub rows: Vec<Vec<Value>>,
}

impl Answer {
    /// Takes what one page adds: columns once, update type and count, rows.
    pub(crate) fn read_page(&mut self, page: &Page) {
        if self.columns.is_empty() {
            if let Some(Value::Array(cols)) = &page.columns {
                self.columns = cols
                    .iter()
                    .map(|c| Column {
                        name: text(c, "name"),
                        type_name: text(c, "type"),
                    })
                    .collect();
            }
        }
        if let Some(t) = page.update_type.as_ref().and_then(Value::as_str) {
            self.update_type = Some(t.to_string());
        }
        if let Some(n) = page.update_count.as_ref().and_then(Value::as_u64) {
            self.update_count = Some(n);
        }
        if let Some(Value::Array(data)) = &page.data {
            self.rows
                .extend(data.iter().filter_map(|r| r.as_array().cloned()));
        }
    }
}

fn text(v: &Value, key: &str) -> String {
    v.get(key)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}
