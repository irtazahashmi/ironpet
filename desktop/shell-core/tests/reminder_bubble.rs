//! A reminder an agent sets as an automation (`once` trigger, bubble action) reaches the desktop app as a bubble. The bubble below has
//! the shape the server lists after the automation fires. Drawing the notification on a Linux screen is the work of #1310, so this
//! test checks the title and body only, not the buttons.

use ironpet_shell_core::models::Bubble;
use ironpet_shell_core::notify::request_for_bubble;

#[test]
fn a_reminder_bubble_becomes_a_notification_with_its_title_and_body() {
    let bubble: Bubble = serde_json::from_str(
        r#"{"id":"bubble_1","title":"Call the dentist","subtitle":null,"body":"It is 17:00.","lines":[],"notification_id":null,"agent_id":null,"actions":[]}"#,
    )
    .unwrap();
    let request = request_for_bubble(&bubble);
    assert_eq!(request.title, "Call the dentist");
    assert_eq!(request.body, "It is 17:00.");
}
