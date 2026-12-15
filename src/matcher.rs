//! Deterministic matching and uniqueness verification for visible accessibility controls.

use crate::model::ControlItem;

/// Precision tier for a control label match.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum MatchTier {
    Exact,
    Prefix,
    WordBoundary,
    Substring,
}

/// Result of resolving a query against visible controls for action staging or confirmation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UniqueMatch {
    Matched {
        control: ControlItem,
        tier: MatchTier,
    },
    Ambiguous {
        candidates: Vec<ControlItem>,
    },
    None,
}

/// Normalize a label or query into lowercase alphanumeric tokens separated by single spaces.
pub fn normalize_label(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut prev_space = true;

    for ch in raw.chars() {
        if ch.is_alphanumeric() {
            for lower in ch.to_lowercase() {
                out.push(lower);
            }
            prev_space = false;
        } else if !prev_space {
            out.push(' ');
            prev_space = true;
        }
    }

    while out.ends_with(' ') {
        out.pop();
    }
    out
}

fn token_match(norm_label: &str, query_tokens: &[&str]) -> bool {
    if query_tokens.is_empty() {
        return false;
    }
    let label_tokens: Vec<&str> = norm_label.split(' ').collect();
    query_tokens
        .iter()
        .all(|qt| label_tokens.iter().any(|lt| lt == qt))
}

fn classify_match(norm_label: &str, norm_query: &str, query_tokens: &[&str]) -> Option<MatchTier> {
    if norm_query.is_empty() || norm_label.is_empty() {
        return None;
    }
    if norm_label == norm_query {
        return Some(MatchTier::Exact);
    }
    if norm_label.starts_with(norm_query) {
        return Some(MatchTier::Prefix);
    }
    if token_match(norm_label, query_tokens) {
        return Some(MatchTier::WordBoundary);
    }
    if norm_query.chars().count() >= 2 && norm_label.contains(norm_query) {
        return Some(MatchTier::Substring);
    }
    None
}

/// Return all visible controls matching `query`, ordered by match precision then label.
pub fn find_visible_matches(
    controls: &[ControlItem],
    query: &str,
) -> Vec<(ControlItem, MatchTier)> {
    let norm_query = normalize_label(query);
    if norm_query.is_empty() {
        return Vec::new();
    }
    let query_tokens: Vec<&str> = norm_query.split(' ').collect();

    let mut ranked: Vec<(MatchTier, ControlItem)> = controls
        .iter()
        .filter(|c| c.visible)
        .filter_map(|c| {
            let norm_label = normalize_label(&c.label);
            classify_match(&norm_label, &norm_query, &query_tokens).map(|tier| (tier, c.clone()))
        })
        .collect();

    ranked.sort_by(|(tier_a, ctrl_a), (tier_b, ctrl_b)| {
        tier_a
            .cmp(tier_b)
            .then_with(|| {
                ctrl_a
                    .label
                    .to_lowercase()
                    .cmp(&ctrl_b.label.to_lowercase())
            })
            .then_with(|| ctrl_a.id.cmp(&ctrl_b.id))
    });

    ranked
        .into_iter()
        .map(|(tier, ctrl)| (ctrl, tier))
        .collect()
}

/// Resolve `query` to a single unambiguous visible control using tiered precedence.
///
/// Exact matches beat prefix matches, which beat word-boundary matches, which beat
/// substring matches. Multiple matches within the highest matching tier are always
/// rejected as ambiguous.
pub fn match_unique_visible(controls: &[ControlItem], query: &str) -> UniqueMatch {
    let ranked = find_visible_matches(controls, query);
    let Some(best_tier) = ranked.first().map(|(_, tier)| *tier) else {
        return UniqueMatch::None;
    };

    let mut best: Vec<ControlItem> = ranked
        .into_iter()
        .take_while(|(_, tier)| *tier == best_tier)
        .map(|(ctrl, _)| ctrl)
        .collect();

    if best.len() == 1 {
        UniqueMatch::Matched {
            control: best.remove(0),
            tier: best_tier,
        }
    } else {
        UniqueMatch::Ambiguous { candidates: best }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn btn(id: &str, label: &str) -> ControlItem {
        ControlItem::sanitized(id, label, "AXButton", true, true)
    }

    #[test]
    fn normalizes_punctuation_and_case() {
        assert_eq!(
            normalize_label("  Export_Mix - Final! "),
            "export mix final"
        );
        assert_eq!(normalize_label("Save..."), "save");
    }

    #[test]
    fn exact_match_beats_prefix() {
        let controls = vec![btn("b1", "Export"), btn("b2", "Export Mix")];
        assert_eq!(
            match_unique_visible(&controls, "export"),
            UniqueMatch::Matched {
                control: btn("b1", "Export"),
                tier: MatchTier::Exact
            }
        );
    }

    #[test]
    fn duplicate_exact_labels_are_ambiguous() {
        let controls = vec![btn("b1", "Save"), btn("b2", "Save")];
        assert_eq!(
            match_unique_visible(&controls, "save"),
            UniqueMatch::Ambiguous {
                candidates: vec![btn("b1", "Save"), btn("b2", "Save")]
            }
        );
    }

    #[test]
    fn hidden_controls_are_excluded() {
        let controls = vec![
            ControlItem::sanitized("b1", "Export", "AXButton", true, false),
            btn("b2", "Export Mix"),
        ];
        assert_eq!(
            match_unique_visible(&controls, "export"),
            UniqueMatch::Matched {
                control: btn("b2", "Export Mix"),
                tier: MatchTier::Prefix
            }
        );
    }
}
