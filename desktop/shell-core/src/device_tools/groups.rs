//! The tool groups of this computer. Each group has its own switch file, its own tools and its own block on the Permissions page.
//! The file name of a group never changes once released, because it is what an earlier version of the app wrote.

/// A group of tools with one switch.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Group {
    /// The shell and file tools.
    Commands,
    /// The notification tool.
    Notifications,
    /// The screen capture tool.
    Screen,
    /// The tools of the local-command MCP servers that the person added under Settings, Connections, On this computer.
    Connections,
    /// The tools that read and operate the apps on this computer.
    Desktop,
    /// The tools that read and add to Calendar and Reminders (macOS).
    Calendar,
}

impl Group {
    /// The groups the app runs when the server is on this computer. The server runs commands, files and the local MCP servers itself.
    /// On a Mac it also offers desktop control and the screen under the Swift app's tool names, so the app opens notifications and Calendar and Reminders
    /// (the Mac's Swift app has no such tools of its own). On Linux and Windows the app runs desktop control and the screen as well.
    pub fn same_computer(platform: crate::setup::Platform) -> &'static [Group] {
        match platform {
            crate::setup::Platform::Mac => &[Group::Notifications, Group::Calendar],
            _ => &[Group::Notifications, Group::Screen, Group::Desktop],
        }
    }

    /// Whether the app offers this group to a server on this computer.
    pub fn runs_for_same_computer(self, platform: crate::setup::Platform) -> bool {
        Self::same_computer(platform).contains(&self)
    }

    /// Every group, in the order the Permissions page draws them.
    pub const ALL: [Group; 6] = [Group::Commands, Group::Notifications, Group::Screen, Group::Connections, Group::Desktop, Group::Calendar];

    /// The name the e2e hook and the log use for the group.
    pub fn id(self) -> &'static str {
        match self {
            Self::Commands => "commands",
            Self::Notifications => "notifications",
            Self::Screen => "screen",
            Self::Connections => "connections",
            Self::Desktop => "desktop",
            Self::Calendar => "calendar",
        }
    }

    /// The group named `id`.
    pub fn from_id(id: &str) -> Option<Group> {
        Self::ALL.into_iter().find(|group| group.id() == id)
    }

    /// The file in the app's config folder that holds the group's switch.
    pub fn switch_file(self) -> &'static str {
        match self {
            Self::Commands => "device-tools.json",
            Self::Notifications => "device-notify.json",
            Self::Screen => "device-screen.json",
            Self::Connections => "device-connections-switch.json",
            Self::Desktop => "device-desktop.json",
            Self::Calendar => "device-calendar.json",
        }
    }

    /// The title of the group's block on the Permissions page, and the name of its toggle in the texts an agent reads.
    pub fn title(self) -> &'static str {
        match self {
            Self::Commands => "Commands and files",
            Self::Notifications => "Notifications",
            Self::Screen => "Screen",
            Self::Connections => "Connections on this computer",
            Self::Desktop => "Desktop control",
            Self::Calendar => "Calendar and Reminders",
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_groups_have_fixed_ids_files_and_titles() {
        assert_eq!(Group::ALL, [Group::Commands, Group::Notifications, Group::Screen, Group::Connections, Group::Desktop, Group::Calendar]);
        assert_eq!((Group::Commands.id(), Group::Commands.switch_file(), Group::Commands.title()), ("commands", "device-tools.json", "Commands and files"));
        assert_eq!((Group::Notifications.id(), Group::Notifications.switch_file(), Group::Notifications.title()), ("notifications", "device-notify.json", "Notifications"));
        assert_eq!((Group::Connections.id(), Group::Connections.switch_file(), Group::Connections.title()), ("connections", "device-connections-switch.json", "Connections on this computer"));
        assert_eq!(Group::from_id("connections"), Some(Group::Connections));
        assert_eq!(Group::from_id("notifications"), Some(Group::Notifications));
        assert_eq!((Group::Screen.id(), Group::Screen.switch_file(), Group::Screen.title()), ("screen", "device-screen.json", "Screen"));
        assert_eq!(Group::from_id("screen"), Some(Group::Screen));
        assert_eq!((Group::Desktop.id(), Group::Desktop.switch_file(), Group::Desktop.title()), ("desktop", "device-desktop.json", "Desktop control"));
        assert_eq!(Group::from_id("desktop"), Some(Group::Desktop));
        assert_eq!((Group::Calendar.id(), Group::Calendar.switch_file(), Group::Calendar.title()), ("calendar", "device-calendar.json", "Calendar and Reminders"));
        assert_eq!(Group::from_id("calendar"), Some(Group::Calendar));
        assert_eq!(Group::from_id("microphone"), None);
    }

    #[test]
    fn a_server_on_this_computer_gets_only_the_groups_the_app_must_run() {
        use crate::setup::Platform;
        assert_eq!(Group::same_computer(Platform::Mac), [Group::Notifications, Group::Calendar]);
        assert_eq!(Group::same_computer(Platform::Linux), [Group::Notifications, Group::Screen, Group::Desktop]);
        assert_eq!(Group::same_computer(Platform::Windows), [Group::Notifications, Group::Screen, Group::Desktop]);
        for platform in [Platform::Mac, Platform::Linux, Platform::Windows] {
            assert!(!Group::Commands.runs_for_same_computer(platform) && !Group::Connections.runs_for_same_computer(platform));
        }
        assert!(!Group::Screen.runs_for_same_computer(Platform::Mac) && !Group::Desktop.runs_for_same_computer(Platform::Mac));
    }

    #[test]
    fn no_two_groups_share_a_switch_file() {
        let files: std::collections::HashSet<_> = Group::ALL.iter().map(|g| g.switch_file()).collect();
        assert_eq!(files.len(), Group::ALL.len());
    }
}
