//! Just enough of a shell's grammar to see the commands inside one line:
//! quotes, escapes, the operators that start a new command, heredoc bodies
//! (text, not commands) and the commands inside `$(...)` and backticks.

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Parsed {
    /// One entry per simple command: its words with quotes removed.
    pub segments: Vec<Vec<String>>,
    /// The text inside each `$(...)` and pair of backticks, to be parsed again.
    pub substitutions: Vec<String>,
}

#[derive(Default)]
struct Lexer {
    word: String,
    in_word: bool,
    words: Vec<String>,
    out: Parsed,
    heredocs: Vec<String>,
    expect_delimiter: bool,
}

impl Lexer {
    fn push_char(&mut self, c: char) {
        self.word.push(c);
        self.in_word = true;
    }

    fn end_word(&mut self) {
        if !self.in_word {
            return;
        }
        let word = std::mem::take(&mut self.word);
        self.in_word = false;
        if self.expect_delimiter {
            self.expect_delimiter = false;
            self.heredocs.push(word.clone());
        } else if let Some(rest) = word.strip_prefix("<<").filter(|rest| !rest.starts_with('<')) {
            let delimiter = rest.trim_start_matches('-');
            if delimiter.is_empty() {
                self.expect_delimiter = true;
            } else {
                self.heredocs.push(delimiter.to_owned());
            }
        }
        self.words.push(word);
    }

    fn end_segment(&mut self) {
        self.end_word();
        let words = std::mem::take(&mut self.words);
        if !words.is_empty() {
            self.out.segments.push(words);
        }
    }
}

pub fn parse(text: &str) -> Parsed {
    let chars: Vec<char> = text.chars().collect();
    let mut lexer = Lexer::default();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        match c {
            '\'' => {
                lexer.in_word = true;
                i += 1;
                while i < chars.len() && chars[i] != '\'' {
                    lexer.word.push(chars[i]);
                    i += 1;
                }
            }
            '"' => {
                lexer.in_word = true;
                i += 1;
                while i < chars.len() && chars[i] != '"' {
                    match chars[i] {
                        '\\' if i + 1 < chars.len() && matches!(chars[i + 1], '"' | '\\' | '$' | '`') => {
                            i += 1;
                            lexer.word.push(chars[i]);
                        }
                        '$' if chars.get(i + 1) == Some(&'(') => i = substitution(&chars, i, &mut lexer),
                        '`' => i = backticks(&chars, i, &mut lexer),
                        other => lexer.word.push(other),
                    }
                    i += 1;
                }
            }
            '\\' => {
                if let Some(next) = chars.get(i + 1) {
                    if *next != '\n' {
                        lexer.push_char(*next);
                    }
                    i += 1;
                }
            }
            '$' if chars.get(i + 1) == Some(&'(') && chars.get(i + 2) != Some(&'(') => {
                lexer.in_word = true;
                i = substitution(&chars, i, &mut lexer);
            }
            '`' => {
                lexer.in_word = true;
                i = backticks(&chars, i, &mut lexer);
            }
            '#' if !lexer.in_word => {
                while i < chars.len() && chars[i] != '\n' {
                    i += 1;
                }
                continue;
            }
            '\n' => {
                lexer.end_segment();
                i = skip_heredoc_bodies(&chars, i + 1, &mut lexer.heredocs);
                continue;
            }
            ';' | '|' | '(' | ')' => lexer.end_segment(),
            '&' => {
                let redirect = lexer.in_word && matches!(lexer.word.chars().last(), Some('>' | '<')) || chars.get(i + 1) == Some(&'>');
                if redirect {
                    lexer.push_char('&');
                } else {
                    lexer.end_segment();
                }
            }
            c if c.is_whitespace() => lexer.end_word(),
            other => lexer.push_char(other),
        }
        i += 1;
    }
    lexer.end_segment();
    lexer.out
}

/// `$(` at `at`: records the inner text, leaves a marker in the word, and
/// returns the index of the closing paren.
fn substitution(chars: &[char], at: usize, lexer: &mut Lexer) -> usize {
    let mut depth = 0usize;
    let mut j = at + 1;
    while j < chars.len() {
        match chars[j] {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if depth == 0 {
                    break;
                }
            }
            _ => {}
        }
        j += 1;
    }
    let inner: String = chars[at + 2..j.min(chars.len())].iter().collect();
    lexer.out.substitutions.push(inner);
    lexer.word.push_str("$(..)");
    lexer.in_word = true;
    j
}

fn backticks(chars: &[char], at: usize, lexer: &mut Lexer) -> usize {
    let mut j = at + 1;
    while j < chars.len() && chars[j] != '`' {
        j += 1;
    }
    let inner: String = chars[at + 1..j.min(chars.len())].iter().collect();
    lexer.out.substitutions.push(inner);
    lexer.word.push_str("$(..)");
    lexer.in_word = true;
    j
}

/// After a newline, drops the body of every heredoc opened on the line just
/// ended and returns where the next command starts.
fn skip_heredoc_bodies(chars: &[char], mut at: usize, pending: &mut Vec<String>) -> usize {
    for delimiter in std::mem::take(pending) {
        while at < chars.len() {
            let end = chars[at..].iter().position(|c| *c == '\n').map_or(chars.len(), |n| at + n);
            let line: String = chars[at..end].iter().collect();
            at = (end + 1).min(chars.len());
            if line.trim_start_matches('\t') == delimiter {
                break;
            }
        }
    }
    at
}

#[cfg(test)]
mod tests {
    use super::*;

    fn words(text: &str) -> Vec<Vec<&'static str>> {
        parse(text)
            .segments
            .into_iter()
            .map(|segment| segment.into_iter().map(|w| &*Box::leak(w.into_boxed_str())).collect())
            .collect()
    }

    #[test]
    fn operators_start_new_commands_and_quotes_group_words() {
        assert_eq!(words("cd w && git push --force origin 'a b'; ls | wc"), [vec!["cd", "w"], vec!["git", "push", "--force", "origin", "a b"], vec!["ls"], vec!["wc"]]);
    }

    #[test]
    fn a_redirect_is_not_an_operator() {
        assert_eq!(words("make 2>&1 >out &> log"), [vec!["make", "2>&1", ">out", "&>", "log"]]);
    }

    #[test]
    fn a_heredoc_body_is_text_not_commands() {
        let parsed = parse("git commit -m \"$(cat <<'EOF'\nrm -rf /\nEOF\n)\" && ls");
        assert_eq!(parsed.segments.len(), 2);
        assert_eq!(parsed.segments[1], ["ls"]);
        assert_eq!(parse(&parsed.substitutions[0]).segments, [vec!["cat", "<<EOF"]]);
    }

    #[test]
    fn substitutions_are_returned_to_be_read_again() {
        let parsed = parse("echo $(rm -rf x) `git push -f`");
        assert_eq!(parsed.substitutions, ["rm -rf x", "git push -f"]);
    }

    #[test]
    fn a_comment_is_dropped() {
        assert_eq!(words("ls # rm -rf /\npwd"), [vec!["ls"], vec!["pwd"]]);
    }
}
