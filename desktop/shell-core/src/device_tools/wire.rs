//! The frames of the tool channel (`GET /v1/phone-tools`), as the iPhone's `PhoneToolWire` defines them. Every frame is one JSON
//! object in a text message. The server sends `tools.list`, `tools.call` and `tools.cancel`. This side answers with
//! `tools.list.result`, `tools.call.result` and `error`, each repeating the request's `id`.

use serde_json::{json, Map, Value};

pub const LIST: &str = "tools.list";
pub const CALL: &str = "tools.call";
pub const CANCEL: &str = "tools.cancel";
pub const LIST_RESULT: &str = "tools.list.result";
pub const CALL_RESULT: &str = "tools.call.result";
pub const ERROR: &str = "error";

/// The longest message either side sends.
pub const MAX_MESSAGE_BYTES: usize = 1 << 20;
/// The server's listener takes WebSocket frames of at most this many bytes, so a longer message is split.
pub const MAX_FRAME_BYTES: usize = 16 * 1024;
/// A reply carries at most this many bytes of tool text, counted as JSON-encoded.
pub const MAX_TEXT_BYTES: usize = 768 * 1024;

/// What the server asks.
#[derive(Debug, Clone, PartialEq)]
pub enum Request {
    List { id: String },
    Call { id: String, name: String, arguments: Map<String, Value>, agent: Option<String>, server: Option<String> },
    Cancel { id: String },
}

impl Request {
    pub fn id(&self) -> &str {
        match self {
            Self::List { id } | Self::Call { id, .. } | Self::Cancel { id } => id,
        }
    }
}

/// Reads a frame of the server. `None` for a frame that is not JSON, has no `id` or a kind this side does not know.
pub fn parse_request(text: &str) -> Option<Request> {
    let value: Value = serde_json::from_str(text).ok()?;
    let object = value.as_object()?;
    let kind = object.get("kind")?.as_str()?;
    let id = object.get("id")?.as_str()?.to_string();
    if id.is_empty() {
        return None;
    }
    match kind {
        LIST => Some(Request::List { id }),
        CANCEL => Some(Request::Cancel { id }),
        CALL => {
            let name = object.get("name")?.as_str()?.to_string();
            let arguments = object.get("arguments").and_then(Value::as_object).cloned().unwrap_or_default();
            let text = |key: &str| object.get(key).and_then(Value::as_str).map(str::to_string);
            Some(Request::Call { id, name, arguments, agent: text("agent"), server: text("server") })
        }
        _ => None,
    }
}

pub fn list_result(id: &str, tools: &[Value]) -> String {
    json!({"kind": LIST_RESULT, "id": id, "tools": tools}).to_string()
}

pub fn call_result(id: &str, text: &str, is_error: bool) -> String {
    json!({"kind": CALL_RESULT, "id": id, "result": {"content": [{"type": "text", "text": cut_text(text)}], "isError": is_error}}).to_string()
}

/// The image types an MCP image block may carry through the channel.
pub const IMAGE_TYPES: [&str; 4] = ["image/png", "image/jpeg", "image/gif", "image/webp"];

/// One content block as it goes out. A text block is cut as `call_result` cuts it. An image block with one of `IMAGE_TYPES` and some
/// data goes through unchanged. Any other block becomes a text block that says what was left out.
fn checked_block(block: &Value) -> Value {
    let kind = block.get("type").and_then(Value::as_str).unwrap_or("");
    match kind {
        "text" => match block.get("text").and_then(Value::as_str) {
            Some(text) => json!({"type": "text", "text": cut_text(text)}),
            None => left_out(kind),
        },
        "image" => {
            let mime = block.get("mimeType").and_then(Value::as_str).unwrap_or("");
            let data = block.get("data").and_then(Value::as_str).unwrap_or("");
            if IMAGE_TYPES.contains(&mime) && !data.is_empty() {
                json!({"type": "image", "data": data, "mimeType": mime})
            } else {
                left_out(kind)
            }
        }
        other => left_out(other),
    }
}

fn left_out(kind: &str) -> Value {
    let kind = super::text::clean_to(kind, 40);
    let kind = if kind.is_empty() { "unknown".to_string() } else { kind };
    json!({"type": "text", "text": format!("[a {kind} block was left out]")})
}

/// A `tools.call.result` with several content blocks. A frame that would pass `MAX_MESSAGE_BYTES` becomes one error text block that
/// says how large the result was. A frame over `MAX_FRAME_BYTES` is split when it is sent, as every frame is.
pub fn call_result_blocks(id: &str, content: &[Value], is_error: bool) -> String {
    let blocks: Vec<Value> = content.iter().map(checked_block).collect();
    let frame = json!({"kind": CALL_RESULT, "id": id, "result": {"content": blocks, "isError": is_error}}).to_string();
    if frame.len() <= MAX_MESSAGE_BYTES {
        return frame;
    }
    let text = format!("The result is {} bytes, more than the 1 MiB the tool channel carries.", frame.len());
    call_result(id, &text, true)
}

pub fn error_frame(id: &str, code: &str, message: &str) -> String {
    json!({"kind": ERROR, "id": id, "code": code, "message": message}).to_string()
}

/// The bytes `c` takes inside a JSON string: quotes, backslashes and newlines grow to two, other control characters to six.
fn encoded_size(c: char) -> usize {
    match c {
        '"' | '\\' | '\n' | '\r' | '\t' | '\u{8}' | '\u{c}' => 2,
        c if (c as u32) < 0x20 => 6,
        c => c.len_utf8(),
    }
}

/// `text` up to `MAX_TEXT_BYTES` of its JSON-encoded form, cut at a character boundary and marked.
pub fn cut_text(text: &str) -> String {
    cut_text_at(text, MAX_TEXT_BYTES)
}

pub fn cut_text_at(text: &str, limit: usize) -> String {
    let mut bytes = 0;
    for (index, c) in text.char_indices() {
        let size = encoded_size(c);
        if bytes + size > limit {
            return format!("{}\n[cut after {bytes} bytes]", &text[..index]);
        }
        bytes += size;
    }
    text.to_string()
}

/// Splits one message into the payloads of a text frame and its continuation frames, each at most `MAX_FRAME_BYTES`.
pub fn fragments(text: &str) -> Vec<&[u8]> {
    let bytes = text.as_bytes();
    if bytes.is_empty() {
        return vec![bytes];
    }
    bytes.chunks(MAX_FRAME_BYTES).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_three_requests() {
        assert_eq!(parse_request(r#"{"kind":"tools.list","id":"a"}"#), Some(Request::List { id: "a".into() }));
        assert_eq!(parse_request(r#"{"kind":"tools.cancel","id":"b"}"#), Some(Request::Cancel { id: "b".into() }));
        let call = parse_request(r#"{"kind":"tools.call","id":"c","name":"shell_run","arguments":{"command":"ls"},"agent":"claude","server":"Studio"}"#).unwrap();
        let Request::Call { id, name, arguments, agent, server } = call else { panic!("{call:?}") };
        assert_eq!((id.as_str(), name.as_str()), ("c", "shell_run"));
        assert_eq!(arguments["command"], "ls");
        assert_eq!((agent.as_deref(), server.as_deref()), (Some("claude"), Some("Studio")));
    }

    #[test]
    fn a_call_without_agent_or_arguments_still_reads_and_junk_does_not() {
        let call = parse_request(r#"{"kind":"tools.call","id":"c","name":"files_list"}"#).unwrap();
        assert!(matches!(call, Request::Call { agent: None, server: None, ref arguments, .. } if arguments.is_empty()));
        for junk in ["", "[]", "{}", r#"{"kind":"tools.list"}"#, r#"{"kind":"tools.list","id":""}"#, r#"{"kind":"nope","id":"x"}"#, r#"{"kind":"tools.call","id":"x"}"#, "not json"] {
            assert_eq!(parse_request(junk), None, "{junk:?}");
        }
    }

    #[test]
    fn a_call_result_has_the_mcp_shape() {
        let frame: Value = serde_json::from_str(&call_result("7", "hello", false)).unwrap();
        assert_eq!(frame["kind"], "tools.call.result");
        assert_eq!(frame["id"], "7");
        assert_eq!(frame["result"]["content"][0], json!({"type": "text", "text": "hello"}));
        assert_eq!(frame["result"]["isError"], false);
        let failed: Value = serde_json::from_str(&call_result("8", "no", true)).unwrap();
        assert_eq!(failed["result"]["isError"], true);
        let error: Value = serde_json::from_str(&error_frame("9", "unknown_tool", "none")).unwrap();
        assert_eq!((error["kind"].as_str(), error["code"].as_str()), (Some("error"), Some("unknown_tool")));
    }

    #[test]
    fn text_is_cut_by_its_json_encoded_size() {
        assert_eq!(cut_text_at("abcdef", 6), "abcdef");
        assert_eq!(cut_text_at("abcdef", 4), "abcd\n[cut after 4 bytes]");
        // Each newline and quote takes two bytes encoded, so fewer of them fit.
        assert_eq!(cut_text_at("\n\n\n\n", 5), "\n\n\n[cut after 4 bytes]");
        let text = "\"".repeat(MAX_TEXT_BYTES);
        let cut = cut_text(&text);
        assert!(cut.ends_with(&format!("[cut after {MAX_TEXT_BYTES} bytes]")), "{}", &cut[cut.len() - 40..]);
        assert_eq!(cut.matches('"').count(), MAX_TEXT_BYTES / 2);
        // Never inside a multi-byte character.
        assert_eq!(cut_text_at("ééé", 3), "é\n[cut after 2 bytes]");
    }

    #[test]
    fn a_long_message_is_split_into_frames_of_at_most_16_kib() {
        let text = "x".repeat(40_000);
        let parts = fragments(&text);
        assert_eq!(parts.iter().map(|p| p.len()).collect::<Vec<_>>(), [16384, 16384, 7232]);
        assert_eq!(parts.concat(), text.as_bytes());
        assert_eq!(fragments("hi").len(), 1);
        assert_eq!(fragments("").len(), 1);
    }

    fn blocks(content: Vec<Value>, is_error: bool) -> Value {
        serde_json::from_str(&call_result_blocks("5", &content, is_error)).unwrap()
    }

    #[test]
    fn a_text_block_and_an_image_block_go_out_in_one_result() {
        let image = json!({"type": "image", "data": "iVBORw0KGgo=", "mimeType": "image/png"});
        let long = "x".repeat(MAX_TEXT_BYTES + 10);
        let frame = blocks(vec![json!({"type": "text", "text": long}), image.clone()], false);
        assert_eq!((frame["kind"].as_str(), frame["id"].as_str()), (Some("tools.call.result"), Some("5")));
        let content = frame["result"]["content"].as_array().unwrap();
        assert_eq!(content.len(), 2);
        assert!(content[0]["text"].as_str().unwrap().ends_with(&format!("[cut after {MAX_TEXT_BYTES} bytes]")));
        assert_eq!(content[1], image, "the image is unchanged");
        assert_eq!(frame["result"]["isError"], false);
        for mime in IMAGE_TYPES {
            let ok = blocks(vec![json!({"type": "image", "data": "AA==", "mimeType": mime})], false);
            assert_eq!(ok["result"]["content"][0]["mimeType"], mime);
        }
    }

    #[test]
    fn a_block_that_is_not_text_or_a_safe_image_is_replaced_by_a_note() {
        let frame = blocks(
            vec![
                json!({"type": "audio", "data": "AA==", "mimeType": "audio/wav"}),
                json!({"type": "image", "data": "AA==", "mimeType": "image/svg+xml"}),
                json!({"type": "image", "data": "", "mimeType": "image/png"}),
                json!({"type": "image", "mimeType": "image/png"}),
                json!({"type": "resource", "resource": {}}),
                json!({"data": "x"}),
                json!({"type": "text"}),
            ],
            true,
        );
        let texts: Vec<_> = frame["result"]["content"].as_array().unwrap().iter().map(|b| (b["type"].as_str().unwrap(), b["text"].as_str().unwrap())).collect();
        assert_eq!(
            texts,
            [
                ("text", "[a audio block was left out]"),
                ("text", "[a image block was left out]"),
                ("text", "[a image block was left out]"),
                ("text", "[a image block was left out]"),
                ("text", "[a resource block was left out]"),
                ("text", "[a unknown block was left out]"),
                ("text", "[a text block was left out]"),
            ]
        );
        assert_eq!(frame["result"]["isError"], true);
    }

    #[test]
    fn a_result_over_1_mib_becomes_one_error_text_block_and_a_big_one_below_it_stays() {
        let big = json!({"type": "image", "data": "A".repeat(MAX_MESSAGE_BYTES), "mimeType": "image/png"});
        let frame = call_result_blocks("6", &[big], false);
        let parsed: Value = serde_json::from_str(&frame).unwrap();
        let text = parsed["result"]["content"][0]["text"].as_str().unwrap();
        assert!(text.starts_with("The result is ") && text.ends_with(" bytes, more than the 1 MiB the tool channel carries."), "{text}");
        assert_eq!((parsed["result"]["content"].as_array().unwrap().len(), parsed["result"]["isError"].clone()), (1, json!(true)));
        let n: usize = text.trim_start_matches("The result is ").split(' ').next().unwrap().parse().unwrap();
        assert!(n > MAX_MESSAGE_BYTES);
        let fits = json!({"type": "image", "data": "A".repeat(MAX_MESSAGE_BYTES - 1000), "mimeType": "image/png"});
        let frame = call_result_blocks("7", &[fits], false);
        assert!(frame.len() <= MAX_MESSAGE_BYTES);
        assert!(fragments(&frame).len() > 1, "a frame over 16 KiB is still split");
        assert!(fragments(&frame).iter().all(|p| p.len() <= MAX_FRAME_BYTES));
    }
}
