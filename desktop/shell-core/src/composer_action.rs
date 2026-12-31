//! The one button inside the composer field. A port of the Mac's `ComposerAction` (IronPetKit), which is also the iPhone's rule, so the
//! three apps show the same button in the same state.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ComposerAction {
    Stop,
    Send,
    StartVoiceMode,
    EndVoiceMode,
    StopAndEndVoiceMode,
    /// A recording or upload runs, so voice mode cannot start. The button shows and does nothing.
    VoiceModeBusy,
    /// Voice is off and nothing is typed: the send arrow, disabled.
    SendDisabled,
}

impl ComposerAction {
    /// `can_send` already excludes whitespace-only text. `voice_idle` is false while a recording or upload runs.
    pub fn current(can_send: bool, running: bool, voice_available: bool, voice_mode_on: bool, voice_idle: bool) -> Self {
        if can_send {
            return Self::Send;
        }
        // A spoken message starts a turn, so voice mode and a running turn overlap. Both stay reachable.
        if voice_available && voice_mode_on {
            return if running { Self::StopAndEndVoiceMode } else { Self::EndVoiceMode };
        }
        if running {
            return Self::Stop;
        }
        if !voice_available {
            return Self::SendDisabled;
        }
        if voice_idle {
            Self::StartVoiceMode
        } else {
            Self::VoiceModeBusy
        }
    }

    /// The text of the button's tooltip, as the Mac words it. Empty when the button has none.
    pub fn help(self, running: bool) -> &'static str {
        match self {
            Self::Stop => "Stop",
            Self::Send if running => "Queue (Enter)",
            Self::Send | Self::SendDisabled => "Send (Enter)",
            Self::StartVoiceMode => "Start voice mode",
            Self::EndVoiceMode | Self::StopAndEndVoiceMode => "End voice mode",
            Self::VoiceModeBusy => "Voice mode",
        }
    }

    /// The VoiceOver and screen reader label.
    pub fn label(self) -> &'static str {
        match self {
            Self::Stop => "Stop",
            Self::Send | Self::SendDisabled => "Send",
            Self::StartVoiceMode | Self::VoiceModeBusy => "Voice mode",
            Self::EndVoiceMode | Self::StopAndEndVoiceMode => "End voice mode",
        }
    }
}

/// Where a finished voice note's text goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Landing {
    /// Sent at once.
    Send,
    /// Put in the message field, for the person to read and send.
    Field,
}

/// Where the text came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TextSource {
    /// A voice note recorded in ironpet, from the microphone button or the voice note shortcut.
    VoiceNote,
    /// A spoken message of voice mode. It is always sent, whatever the setting.
    VoiceMode,
    /// Text from Wispr Flow, pasted or typed.
    Other,
}

/// The Mac's rule (`ChatViewModel`, `sendAfterDictation`): a voice note is sent when the setting is on, and text from anywhere else is
/// never sent by itself.
pub fn landing(source: TextSource, send_after_dictation: bool) -> Landing {
    match source {
        TextSource::VoiceMode => Landing::Send,
        TextSource::VoiceNote if send_after_dictation => Landing::Send,
        TextSource::VoiceNote | TextSource::Other => Landing::Field,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ComposerAction::*;

    #[test]
    fn text_to_send_always_gives_the_send_arrow() {
        for running in [false, true] {
            for voice in [false, true] {
                for mode in [false, true] {
                    for idle in [false, true] {
                        assert_eq!(ComposerAction::current(true, running, voice, mode, idle), Send);
                    }
                }
            }
        }
    }

    #[test]
    fn voice_mode_on_ends_it_and_with_a_running_turn_offers_stop_too() {
        assert_eq!(ComposerAction::current(false, false, true, true, true), EndVoiceMode);
        assert_eq!(ComposerAction::current(false, false, true, true, false), EndVoiceMode);
        assert_eq!(ComposerAction::current(false, true, true, true, true), StopAndEndVoiceMode);
    }

    #[test]
    fn a_running_turn_with_nothing_typed_gives_stop() {
        assert_eq!(ComposerAction::current(false, true, true, false, true), Stop);
        assert_eq!(ComposerAction::current(false, true, false, false, true), Stop);
        // Voice mode cannot be on without voice, so the voice mode flag is ignored there.
        assert_eq!(ComposerAction::current(false, true, false, true, true), Stop);
        assert_eq!(ComposerAction::current(false, false, false, true, true), SendDisabled);
    }

    #[test]
    fn without_voice_the_send_arrow_shows_disabled() {
        assert_eq!(ComposerAction::current(false, false, false, false, true), SendDisabled);
        assert_eq!(ComposerAction::current(false, false, false, false, false), SendDisabled);
    }

    #[test]
    fn an_idle_field_with_voice_gives_the_voice_mode_button_and_a_recording_makes_it_busy() {
        assert_eq!(ComposerAction::current(false, false, true, false, true), StartVoiceMode);
        assert_eq!(ComposerAction::current(false, false, true, false, false), VoiceModeBusy);
    }

    #[test]
    fn the_words_are_the_macs() {
        assert_eq!(StartVoiceMode.help(false), "Start voice mode");
        assert_eq!(StartVoiceMode.label(), "Voice mode");
        assert_eq!(EndVoiceMode.help(false), "End voice mode");
        assert_eq!(Send.help(true), "Queue (Enter)");
        assert_eq!(Send.help(false), "Send (Enter)");
    }

    #[test]
    fn a_voice_note_is_sent_only_when_the_setting_is_on_and_other_text_never() {
        assert_eq!(landing(TextSource::VoiceNote, true), Landing::Send);
        assert_eq!(landing(TextSource::VoiceNote, false), Landing::Field);
        for setting in [false, true] {
            assert_eq!(landing(TextSource::Other, setting), Landing::Field);
            assert_eq!(landing(TextSource::VoiceMode, setting), Landing::Send);
        }
    }
}
