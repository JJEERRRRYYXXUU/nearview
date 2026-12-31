//! Explicit live and composed keyboard input. Never turn a snippet into a command.
//! Foreground UI owns timing. Each transition still goes through the grant ledger.
use crate::{
    input::{Action, Control},
    Error, Result,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum Sticky {
    Off = 0,
    Once = 1,
    Locked = 2,
}

/// First tap sends a down immediately. The second can upgrade ownership without
/// synthesizing a second down. A locked key always releases on the next tap.
pub fn sticky_tap(held: bool, locked: bool, interval_ms: u64) -> Sticky {
    if !held {
        Sticky::Once
    } else if !locked && interval_ms <= 320 {
        Sticky::Locked
    } else {
        Sticky::Off
    }
}

/// USB usage for a physical shortcut. Non-shortcut text never goes through
/// a keyboard-layout conversion. Never reinterpret an IME phrase as one key.
pub fn usage(text: &str) -> Option<u16> {
    if text.len() != 1 {
        return None;
    }
    let byte = text.as_bytes()[0].to_ascii_lowercase();
    if byte.is_ascii_lowercase() {
        return Some(4 + u16::from(byte - b'a'));
    }
    let pairs = [
        ("1!", 30),
        ("2@", 31),
        ("3#", 32),
        ("4$", 33),
        ("5%", 34),
        ("6^", 35),
        ("7&", 36),
        ("8*", 37),
        ("9(", 38),
        ("0)", 39),
        ("\r\n", 40),
        ("\t", 43),
        (" ", 44),
        ("-_", 45),
        ("=+", 46),
        ("[{", 47),
        ("]}", 48),
        ("\\|", 49),
        (";:", 51),
        ("'\"", 52),
        ("\x60~", 53),
        (",<", 54),
        (".>", 55),
        ("/?", 56),
    ];
    pairs
        .iter()
        .find_map(|(chars, key)| chars.as_bytes().contains(&byte).then_some(*key))
}

/// Validate the entire draft before submitting its first character. Split only
/// between Unicode scalars. Each part is a wire-safe text chunk or an explicit
/// Return/Tab. CRLF becomes a single Return, with no implicit trailing Return.
pub fn parts(text: &str) -> Result<Vec<String>> {
    if text.is_empty() || text.len() > 8192 {
        return Err(Error::Malformed);
    }
    let mut events = 0;
    let mut parts = Vec::new();
    let mut chunk = String::new();
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        let special = matches!(c, '\n' | '\r' | '\t');
        if !special && c.is_control() {
            return Err(Error::Malformed);
        }
        if (special || chunk.len() + c.len_utf8() > 1024) && !chunk.is_empty() {
            parts.push(std::mem::take(&mut chunk));
            events += 1;
        }
        if special {
            if c == '\r' && chars.peek() == Some(&'\n') {
                chars.next();
            }
            parts.push(if c == '\t' { "\t" } else { "\n" }.into());
            events += 2;
        } else {
            chunk.push(c);
        }
        if events > 64 {
            return Err(Error::Malformed);
        }
    }
    if !chunk.is_empty() {
        if events >= 64 {
            return Err(Error::Malformed);
        }
        parts.push(chunk);
    }
    Ok(parts)
}

pub fn compose(text: &str) -> Result<Vec<Action>> {
    let mut actions = Vec::new();
    for part in parts(text)? {
        let usage = match part.as_str() {
            "\t" => 43,
            "\n" => 40,
            _ => {
                actions.push(Action::Text(part));
                continue;
            }
        };
        let control = Control::Key(usage);
        actions.extend([
            Action::Change(control, true),
            Action::Change(control, false),
        ]);
    }
    Ok(actions)
}
