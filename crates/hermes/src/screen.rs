//! A pane read as lines, with terminal control sequences removed.
//!
//! `pane.read --source visible` normally hands over plain text, but a caller
//! that reads the grid with colours keeps the escapes; dropping them here makes
//! the panel parsers work on either.

/// The screen split into lines: escapes and carriage returns gone, right blanks trimmed.
pub(crate) fn lines(screen: &str) -> Vec<String> {
    screen.split('\n').map(clean).collect()
}

fn clean(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut chars = line.chars();
    while let Some(c) = chars.next() {
        if c == '\r' {
            continue;
        }
        if c != '\u{1b}' {
            out.push(c);
            continue;
        }
        match chars.next() {
            // CSI: parameters and intermediates up to a final byte in 0x40..=0x7e.
            Some('[') => {
                for c in chars.by_ref() {
                    if ('@'..='~').contains(&c) {
                        break;
                    }
                }
            }
            // OSC: runs to BEL or the ST pair.
            Some(']') => {
                let mut after_esc = false;
                for c in chars.by_ref() {
                    if c == '\u{7}' || (after_esc && c == '\\') {
                        break;
                    }
                    after_esc = c == '\u{1b}';
                }
            }
            _ => {}
        }
    }
    out.trim_end().to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn drops_csi_and_osc_escapes() {
        let raw = "\u{1b}[31m⚠\u{1b}[0m \u{1b}]0;title\u{7}❯\r";
        assert_eq!(lines(raw), vec!["⚠ ❯".to_owned()]);
    }
}
