//! Settings, Inbox: what scans add items and the review of open items.

use gpui::{div, prelude::*, Context, Div};
use ironpet_shell_core::data_actions::Action;

use super::{SettingsView, group, muted};
use crate::ui;

const INBOX_SCAN_NOTE: &str = "Chats and the screen are off by default, since each scan sends text to an agent. The chat goes to its own agent, the screen text to the agent of the current chat and a meeting's action items to the summary agent. The agent only answers: it can add an item or add information to one, and never marks anything done. An item already in the Inbox is not added again, and one you removed does not come back. Apps on the screen capture skip list and secure fields are never read.";
const INBOX_REVIEW_NOTE: &str = "An agent looks at each item's pull request, ticket, mail thread or calendar event with the same tools as the chat: your MCP servers and command-line tools such as gh, acli, gws and hc. It runs in the permission mode you picked for the agent in the chat, and a request that mode still asks about is refused. It resolves an item only with evidence it read, adds a dated note with the current state, and merges items about the same thing. The prompt tells it to only read, never to comment, reply, merge or change anything outside ironpet. Items added in the last hour and items labelled keep are skipped. Each run sends item titles and notes to your chat's agent. Off by default.";

impl SettingsView {
    /// The Mac's plain button row: the button at the left edge with no text beside it, and what pressing it ended with under it.
    fn data_button_row(&self, action: Action, colour: u32, cx: &mut Context<Self>) -> Vec<Div> {
        match self.data_button(action, colour, cx) {
            Err(reason) => vec![muted(reason).py_2()],
            Ok(press) => {
                let mut rows = vec![div().py_2().flex().child(press)];
                rows.extend(self.data_followups(action, cx));
                rows
            }
        }
    }

    pub(super) fn inbox_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let mut review = vec![
            self.toggle_row("tasks.inboxReview", cx),
            self.stepper_row("tasks.inboxReviewMinutes", cx),
        ];
        review.extend(self.data_button_row(Action::ReviewInbox, ui::palette().text, cx));
        vec![
            group(
                None,
                vec![
                    self.toggle_row("tasks.inboxScan", cx),
                    self.toggle_row("tasks.meetingSuggestions", cx),
                    self.stepper_row("tasks.inboxScanMinutes", cx),
                    self.toggle_row("tasks.inboxScanScreen", cx),
                    self.toggle_row("tasks.inboxScanBubbles", cx),
                ],
                Some(INBOX_SCAN_NOTE.into()),
            ),
            group(None, review, Some(INBOX_REVIEW_NOTE.into())),
        ]
    }
}
