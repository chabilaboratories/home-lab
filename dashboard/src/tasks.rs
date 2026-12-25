//! Reads the GitHub board through the GitHub command-line tool, which keeps the
//! sign-in. This program never sees it.

use crate::config::Config;
use crate::run::run;
use serde_json::{Value, json};
use std::time::Duration;

pub fn load(config: &Config, project: u64) -> Result<Value, String> {
    let project = project.to_string();
    let args = [
        "project",
        "item-list",
        &project,
        "--owner",
        config.board_owner(),
        "--format",
        "json",
        "--limit",
        "500",
    ];
    let text = run(&config.gh, &args, Duration::from_secs(45)).map_err(explain)?;
    let board = serde_json::from_str(&text).map_err(|e| format!("unexpected answer from GitHub: {e}"))?;
    Ok(cards(&board))
}

/// Without a sign-in, the last line from the tool is about a token that nobody needs.
fn explain(error: String) -> String {
    if error.contains("GH_TOKEN") {
        return "Not signed in to GitHub. On this PC, run: gh auth login --scopes read:project".into();
    }
    error
}

fn cards(board: &Value) -> Value {
    let items = board["items"].as_array().map(Vec::as_slice).unwrap_or_default();
    let cards = items.iter().map(|item| {
        let content = &item["content"];
        let (done, total) = progress(content["body"].as_str().unwrap_or_default());
        json!({
            "title": item["title"],
            "status": item["status"].as_str().unwrap_or("No status"),
            "kind": if content["type"] == "PullRequest" { "change" } else { "feature" },
            "number": content["number"],
            "repo": content["repository"].as_str().and_then(|r| r.rsplit('/').next()),
            "url": content["url"],
            "done": done,
            "total": total,
        })
    });
    cards.collect()
}

/// Counts the ticked and total boxes in a card's list.
fn progress(body: &str) -> (usize, usize) {
    let boxes = body.lines().filter_map(|line| {
        let line = line.trim_start().strip_prefix(['-', '*'])?.trim_start().strip_prefix('[')?;
        match line.get(..2)? {
            " ]" => Some(false),
            "x]" | "X]" => Some(true),
            _ => None,
        }
    });
    boxes.fold((0, 0), |(done, total), ticked| (done + usize::from(ticked), total + 1))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn says_how_to_sign_in() {
        let missing = "gh.exe: Alternatively, populate the GH_TOKEN environment variable with a token.";
        assert!(explain(missing.into()).contains("gh auth login"));
        assert_eq!(explain("gh.exe took longer than 45 s".into()), "gh.exe took longer than 45 s");
    }

    #[test]
    fn counts_boxes() {
        assert_eq!(progress("- [ ] a\n- [x] b\n  * [X] c\n- not one\n[x] nor this\n- [link](x)"), (2, 3));
        assert_eq!(progress("- [é] odd"), (0, 0));
        assert_eq!(progress(""), (0, 0));
    }

    #[test]
    fn reads_cards_and_survives_missing_fields() {
        let board = json!({ "items": [
            { "title": "A", "status": "Todo", "content":
                { "type": "Issue", "number": 5, "url": "u", "repository": "me/lab", "body": "- [x] a\n- [ ] b" } },
            { "title": "Draft", "content": { "type": "DraftIssue" } },
        ]});
        let cards = cards(&board);
        assert_eq!(
            (&cards[0]["repo"], &cards[0]["done"], &cards[0]["total"]),
            (&json!("lab"), &json!(1), &json!(2))
        );
        assert_eq!(cards[1]["status"], "No status");
        assert_eq!(super::cards(&json!({})), json!([]));
    }
}
