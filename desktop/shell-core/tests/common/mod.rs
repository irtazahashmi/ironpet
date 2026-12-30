//! Shared by the tests that read the saved window structures.
#![allow(dead_code)]

use ironpet_shell_core::call_roster::CallNode;

pub fn fixture(name: &str) -> String {
    let path = format!("{}/tests/fixtures/rosters/{name}.txt", env!("CARGO_MANIFEST_DIR"));
    std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{path}: {e}"))
}

/// Rebuilds the windows a read of the saved structure gives: titles, classes on groups, values on name labels, nothing else.
pub fn windows(dump: &str) -> Vec<CallNode> {
    let mut roots: Vec<CallNode> = Vec::new();
    let mut stack: Vec<(usize, CallNode)> = Vec::new();
    fn close(to: usize, stack: &mut Vec<(usize, CallNode)>, roots: &mut Vec<CallNode>) {
        while stack.last().is_some_and(|(depth, _)| *depth >= to) {
            let (_, node) = stack.pop().unwrap();
            match stack.last_mut() {
                Some((_, parent)) => parent.children.push(node),
                None => roots.push(node),
            }
        }
    }
    for raw in dump.lines().filter(|l| !l.is_empty()) {
        if raw.starts_with("=== window") {
            close(0, &mut stack, &mut roots);
            continue;
        }
        let indent = raw.len() - raw.trim_start_matches(' ').len();
        let mut node = CallNode::default();
        node.role = "?".into();
        for part in raw.trim_start_matches(' ').split(" | ") {
            let Some((key, value)) = part.split_once('=') else { continue };
            match key {
                "Role" => node.role = value.strip_prefix("AX").unwrap_or(value).to_string(),
                "Title" => node.title = Some(value.to_string()),
                "Value" => node.value = Some(value.to_string()),
                "DOMClassList" => node.dom_classes = value.split(' ').map(str::to_string).collect(),
                "Position" => {
                    let n: Vec<f64> = value.trim_matches(|c| c == '(' || c == ')').split(',').filter_map(|v| v.parse().ok()).collect();
                    if let [x, y] = n[..] {
                        (node.x, node.y) = (x, y);
                    }
                }
                "Size" => {
                    let n: Vec<f64> = value.split('x').filter_map(|v| v.parse().ok()).collect();
                    if let [w, h] = n[..] {
                        (node.width, node.height) = (w, h);
                    }
                }
                _ => {}
            }
        }
        close(indent / 2, &mut stack, &mut roots);
        stack.push((indent / 2, node));
    }
    close(0, &mut stack, &mut roots);
    roots
}
