//! Interruptible command and partial-transcript parser.

use crate::matcher::normalize_label;
use crate::model::{sanitize_text, MAX_COMMAND_CHARS};

/// Structured intent parsed from a typed or finalized voice command.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ParsedIntent {
    Empty,
    Cancel,
    List,
    Show(String),
    Press(String),
    Instead(String),
    Unrecognized(String),
}

/// Immediate interruption detected inside an in-flight partial voice transcript.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PartialInterrupt {
    Cancel { cue: String },
}

fn trim_label_punctuation(raw: &str) -> String {
    let trimmed = raw
        .trim()
        .trim_matches(|c: char| matches!(c, '.' | '!' | '?' | ',' | ';' | ':' | '"' | '\'' | '`'));
    sanitize_text(trimmed, MAX_COMMAND_CHARS)
}

fn strip_leading_word_ci<'a>(input: &'a str, word: &str) -> Option<&'a str> {
    let trimmed = input.trim_start();
    let lower = trimmed.to_lowercase();
    if lower == word {
        return Some("");
    }
    if lower.starts_with(word) {
        let rest = &trimmed[word.len()..];
        let next = rest.chars().next()?;
        if next.is_whitespace() || matches!(next, ',' | ':' | ';') {
            return Some(
                rest.trim_start_matches(|c: char| {
                    c.is_whitespace() || matches!(c, ',' | ':' | ';')
                }),
            );
        }
    }
    None
}

fn strip_trailing_word_ci<'a>(input: &'a str, word: &str) -> Option<&'a str> {
    let trimmed = input
        .trim_end_matches(|c: char| c.is_whitespace() || matches!(c, '.' | '!' | '?' | ',' | ';'));
    let lower = trimmed.to_lowercase();
    if lower.ends_with(word) && trimmed.len() > word.len() {
        let prefix = &trimmed[..trimmed.len() - word.len()];
        let prev = prefix.chars().last()?;
        if prev.is_whitespace() || prev == ',' {
            return Some(prefix.trim_end_matches(|c: char| c.is_whitespace() || c == ','));
        }
    }
    None
}

/// Parse a finalized command from typed input or finalized speech recognition.
pub fn parse_command(raw: &str) -> ParsedIntent {
    let cleaned = sanitize_text(raw, MAX_COMMAND_CHARS);
    if cleaned.is_empty() {
        return ParsedIntent::Empty;
    }

    let normalized = normalize_label(&cleaned);
    if normalized.is_empty() {
        return ParsedIntent::Empty;
    }

    // Immediate cancellation commands.
    if matches!(
        normalized.as_str(),
        "stop"
            | "cancel"
            | "stop that"
            | "cancel that"
            | "stop it"
            | "cancel it"
            | "abort"
            | "nevermind"
            | "never mind"
            | "clear"
            | "wait stop"
            | "wait cancel"
            | "no stop"
            | "no cancel"
    ) {
        return ParsedIntent::Cancel;
    }

    // Strip optional polite filler ("please ...") without altering labels.
    let working = strip_leading_word_ci(&cleaned, "please").unwrap_or(&cleaned);

    // List commands.
    let working_norm = normalize_label(working);
    if matches!(
        working_norm.as_str(),
        "list"
            | "list controls"
            | "list buttons"
            | "show"
            | "show all"
            | "show controls"
            | "show buttons"
    ) {
        return ParsedIntent::List;
    }

    // Redirection: "instead <label>", "instead press <label>", "no instead <label>",
    // "wait press <label>", "no press <label>", "actually press <label>", or "press <label> instead".
    if let Some(rest) = strip_leading_word_ci(working, "instead") {
        let target = strip_leading_word_ci(rest, "press").unwrap_or(rest);
        let label = trim_label_punctuation(target);
        return ParsedIntent::Instead(label);
    }

    for lead in ["no", "wait", "actually"] {
        if let Some(rest) = strip_leading_word_ci(working, lead) {
            if let Some(after_instead) = strip_leading_word_ci(rest, "instead") {
                let target = strip_leading_word_ci(after_instead, "press").unwrap_or(after_instead);
                return ParsedIntent::Instead(trim_label_punctuation(target));
            }
            if let Some(after_press) = strip_leading_word_ci(rest, "press") {
                return ParsedIntent::Instead(trim_label_punctuation(after_press));
            }
        }
    }

    // Show / highlight commands.
    for verb in ["show", "highlight", "find"] {
        if let Some(rest) = strip_leading_word_ci(working, verb) {
            let label = trim_label_punctuation(rest);
            if label.is_empty() {
                return ParsedIntent::List;
            }
            return ParsedIntent::Show(label);
        }
    }

    // Press commands (with optional trailing "instead" -> redirects pending action).
    if let Some(rest) = strip_leading_word_ci(working, "press") {
        if let Some(before_instead) = strip_trailing_word_ci(rest, "instead") {
            return ParsedIntent::Instead(trim_label_punctuation(before_instead));
        }
        return ParsedIntent::Press(trim_label_punctuation(rest));
    }

    // Bare trailing "instead": "<label> instead"
    if let Some(before_instead) = strip_trailing_word_ci(working, "instead") {
        let label = trim_label_punctuation(before_instead);
        if !label.is_empty() {
            return ParsedIntent::Instead(label);
        }
    }

    ParsedIntent::Unrecognized(cleaned)
}

/// Inspect an in-flight partial speech transcript for immediate spoken cancellation cues.
///
/// Recognizes standalone "stop" / "cancel" / "abort" / "never mind" and trailing cancel
/// interruptions (e.g. "press export wait stop"), while avoiding false cancellation when
/// the user explicitly speaks a target button named "Stop" or "Cancel" (e.g. "press cancel"
/// or "show stop").
pub fn detect_partial_interrupt(partial: &str) -> Option<PartialInterrupt> {
    let cleaned = sanitize_text(partial, MAX_COMMAND_CHARS);
    let normalized = normalize_label(&cleaned);
    if normalized.is_empty() {
        return None;
    }

    let tokens: Vec<&str> = normalized.split(' ').collect();

    // Direct standalone cancel phrases.
    if matches!(
        normalized.as_str(),
        "stop"
            | "cancel"
            | "abort"
            | "nevermind"
            | "never mind"
            | "stop that"
            | "cancel that"
            | "stop it"
            | "cancel it"
    ) {
        return Some(PartialInterrupt::Cancel { cue: normalized });
    }

    // Starts with stop/cancel ("stop please", "cancel press", "cancel export").
    if matches!(tokens.first().copied(), Some("stop" | "cancel" | "abort")) {
        return Some(PartialInterrupt::Cancel {
            cue: tokens[0].to_string(),
        });
    }

    // Contains "never mind" / "nevermind".
    if normalized.contains("never mind") || tokens.contains(&"nevermind") {
        return Some(PartialInterrupt::Cancel {
            cue: "never mind".to_string(),
        });
    }

    // Ends with "stop" or "cancel" (or "stop/cancel that/it") unless it is literally
    // an explicit command targeting a button named "stop"/"cancel" ("press cancel", "show stop", "instead cancel").
    let effective_end =
        if tokens.len() >= 2 && matches!(tokens.last().copied(), Some("that" | "it")) {
            &tokens[..tokens.len() - 1]
        } else {
            &tokens[..]
        };

    if let Some(&last) = effective_end.last() {
        if matches!(last, "stop" | "cancel" | "abort") {
            let is_explicit_button_target = effective_end.len() == 2
                && matches!(
                    effective_end[0],
                    "press" | "show" | "highlight" | "find" | "instead"
                );
            if !is_explicit_button_target {
                return Some(PartialInterrupt::Cancel {
                    cue: last.to_string(),
                });
            }
        }
    }

    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_core_commands() {
        assert_eq!(
            parse_command("show Export Mix"),
            ParsedIntent::Show("Export Mix".into())
        );
        assert_eq!(
            parse_command("press Save Draft."),
            ParsedIntent::Press("Save Draft".into())
        );
        assert_eq!(
            parse_command("instead Mute Bus"),
            ParsedIntent::Instead("Mute Bus".into())
        );
        assert_eq!(
            parse_command("instead press Mute Bus"),
            ParsedIntent::Instead("Mute Bus".into())
        );
        assert_eq!(
            parse_command("press Mute Bus instead"),
            ParsedIntent::Instead("Mute Bus".into())
        );
        assert_eq!(parse_command("stop"), ParsedIntent::Cancel);
        assert_eq!(parse_command("Cancel!"), ParsedIntent::Cancel);
        assert_eq!(parse_command("show"), ParsedIntent::List);
        assert_eq!(parse_command("list"), ParsedIntent::List);
    }

    #[test]
    fn partial_interrupt_catches_stop_and_cancel_without_breaking_press_cancel() {
        assert!(detect_partial_interrupt("stop").is_some());
        assert!(detect_partial_interrupt("Cancel").is_some());
        assert!(detect_partial_interrupt("wait stop").is_some());
        assert!(detect_partial_interrupt("press export no cancel").is_some());
        assert!(detect_partial_interrupt("never mind").is_some());
        assert!(detect_partial_interrupt("press cancel").is_none());
        assert!(detect_partial_interrupt("show stop").is_none());
        assert!(detect_partial_interrupt("press export").is_none());
    }
}
