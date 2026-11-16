//! The conductor's speech out: cuts the brain's text as it streams into
//! sentences TTS can read one by one, and takes out what a voice must not read.
//!
//! The brain writes markdown because it is Claude, and a stream delta can stop
//! anywhere, so the cut has to wait for the character after a terminator before
//! it decides: `3.5`, `notes.md` and `v0.1.2` are not three sentences.

/// Words a full stop does not end, so it never splits a sentence from inside one.
const ABBREVIATIONS: &[&str] = &[
    "e.g", "i.e", "etc", "p", "ej", "sr", "sra", "srta", "dr", "dra", "vs", "cf", "aprox", "vol", "num", "núm", "fig", "pág", "pag",
    "mr", "mrs", "ms", "ud", "uds", "cap", "art", "sig",
];

/// Takes a stream of text in and hands back whole sentences.
#[derive(Debug, Default)]
pub struct SentenceCutter {
    buf: String,
    /// Inside a code fence: nothing there is read aloud.
    fenced: bool,
}

impl SentenceCutter {
    pub fn new() -> Self {
        Self::default()
    }

    /// Adds a delta and returns the sentences it completed, cleaned for speech.
    pub fn push(&mut self, delta: &str) -> Vec<String> {
        self.buf.push_str(delta);
        let mut out = Vec::new();
        while let Some(end) = verbatim_break(&self.buf) {
            let raw: String = self.buf.drain(..end).collect();
            if let Some(sentence) = clean(&raw, &mut self.fenced) {
                out.push(sentence);
            }
        }
        out
    }

    /// What is left when the turn ends: no terminator, but it is all we have.
    pub fn finish(&mut self) -> Option<String> {
        let raw = std::mem::take(&mut self.buf);
        clean(&raw, &mut self.fenced)
    }
}

/// Where the first finished sentence ends, past its terminator.
fn verbatim_break(buf: &str) -> Option<usize> {
    let chars: Vec<(usize, char)> = buf.char_indices().collect();
    for (at, &(byte, c)) in chars.iter().enumerate() {
        if c == '\n' {
            // A heading, bullet or fence line ends there even without a full
            // stop: the next line is a new block, not a wrapped sentence.
            let line_start = buf[..byte].rfind('\n').map_or(0, |p| p + 1);
            let line = buf[line_start..byte].trim_start();
            let block = line.starts_with('#') || line.starts_with("- ") || line.starts_with("* ") || line.starts_with("+ ") || line.starts_with("```");
            if block || chars.get(at + 1).is_none_or(|(_, next)| next.is_whitespace()) {
                return Some(byte + 1);
            }
            continue;
        }
        if !is_terminator(c) {
            continue;
        }
        // `?!` and `...` end the sentence together; a lone `.` inside a
        // version or a file name is not a run and dies on the check below.
        let mut last = at;
        while chars.get(last + 1).is_some_and(|(_, next)| is_terminator(*next)) {
            last += 1;
        }
        // A closing `**`, `_` or backtick sits between the terminator and the
        // space: `**Hecho.**` is still one finished sentence.
        let mut after = last + 1;
        while chars.get(after).is_some_and(|(_, next)| matches!(next, '*' | '_' | '`')) {
            after += 1;
        }
        let next = chars.get(after).map(|(_, next)| *next);
        let ends_here = match c {
            '…' => next.is_some(),
            _ => next.is_some_and(char::is_whitespace),
        };
        if !ends_here {
            continue;
        }
        if c == '.' && holds_open(buf, byte) {
            continue;
        }
        let (end, end_char) = chars[after - 1];
        return Some(end + end_char.len_utf8());
    }
    None
}

fn is_terminator(c: char) -> bool {
    matches!(c, '.' | '!' | '?' | '…')
}

/// True when the full stop at `byte` belongs to something else: an
/// abbreviation, a number that lists a line, a decimal, a file name or a
/// version. The last three can't reach here (no space follows them), the first
/// two can.
fn holds_open(buf: &str, byte: usize) -> bool {
    let token = trailing_token(&buf[..byte]).to_lowercase();
    if ABBREVIATIONS.contains(&token.as_str()) {
        return true;
    }
    let line_start = buf[..byte].rfind('\n').map_or(0, |p| p + 1);
    let line = buf[line_start..byte].trim();
    let marker = !token.is_empty()
        && (token.chars().all(|c| c.is_ascii_digit()) || (token.chars().count() == 1 && token.chars().all(|c| c.is_ascii_alphabetic())));
    marker && line == token
}

/// The run of word characters right before a full stop (`p. ej.`, `notes.md`, `w1:p2`).
fn trailing_token(before: &str) -> &str {
    let start = before
        .char_indices()
        .rev()
        .take_while(|(_, c)| c.is_alphanumeric() || matches!(c, '.' | ':' | '/' | '\\' | '-' | '_'))
        .last()
        .map_or(before.len(), |(at, _)| at);
    &before[start..]
}

/// The sentence as a voice should hear it: links say their text, markdown
/// emphasis and code ticks go, list and heading markers drop, whitespace folds.
fn clean(raw: &str, fenced: &mut bool) -> Option<String> {
    let text = strip_blocks(&strip_links(raw), fenced);
    let text = strip_emphasis(&text);
    let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let text = text.trim().to_owned();
    text.chars().any(char::is_alphanumeric).then_some(text)
}

/// `[the guide](https://x)` says `the guide`.
fn strip_links(text: &str) -> String {
    let chars: Vec<char> = text.chars().collect();
    let mut out = String::new();
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == '[' {
            if let Some(close) = chars[i + 1..].iter().position(|c| *c == ']').map(|p| i + 1 + p) {
                if chars.get(close + 1) == Some(&'(') {
                    if let Some(end) = chars[close + 2..].iter().position(|c| *c == ')').map(|p| close + 2 + p) {
                        out.extend(&chars[i + 1..close]);
                        i = end + 1;
                        continue;
                    }
                }
            }
        }
        out.push(chars[i]);
        i += 1;
    }
    out
}

/// Drops fences and everything inside them, heading and bullet markers and
/// horizontal rules, line by line.
fn strip_blocks(text: &str, fenced: &mut bool) -> String {
    let mut kept: Vec<&str> = Vec::new();
    for line in text.split('\n') {
        let mut line = line.trim_start();
        if line.starts_with("```") || line.starts_with("~~~") {
            *fenced = !*fenced;
            continue;
        }
        if *fenced {
            continue;
        }
        let hashes = line.chars().take_while(|c| *c == '#').count();
        if (1..=6).contains(&hashes) && line[hashes..].starts_with(' ') {
            line = line[hashes..].trim_start();
        }
        for bullet in ["- ", "* ", "+ ", "• "] {
            if let Some(rest) = line.strip_prefix(bullet) {
                line = rest.trim_start();
                break;
            }
        }
        let digits = line.chars().take_while(char::is_ascii_digit).count();
        if digits > 0 {
            let rest = &line[digits..];
            if let Some(after) = rest.strip_prefix(". ").or_else(|| rest.strip_prefix(") ")) {
                line = after.trim_start();
            }
        }
        if matches!(line.trim(), "---" | "***" | "___" | "- - -") {
            continue;
        }
        kept.push(line);
    }
    kept.join("\n")
}

/// Removes `**`, `*` and the `_` that wraps a word, leaving `snake_case` alone.
fn strip_emphasis(text: &str) -> String {
    let chars: Vec<char> = text.chars().collect();
    let edge = |c: Option<char>| c.is_none_or(|c| c.is_whitespace() || c.is_ascii_punctuation());
    let mut out = String::new();
    for (at, c) in chars.iter().enumerate() {
        match c {
            '*' | '`' => {}
            '_' => {
                let prev = at.checked_sub(1).and_then(|p| chars.get(p)).copied();
                let next = chars.get(at + 1).copied();
                if !(edge(prev) || edge(next)) {
                    out.push(*c);
                }
            }
            _ => out.push(*c),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cut(input: &str) -> Vec<String> {
        let mut cutter = SentenceCutter::new();
        let mut out = cutter.push(input);
        out.extend(cutter.finish());
        out
    }

    #[test]
    fn sentences_are_cut_at_their_terminators() {
        let cases: &[(&str, &[&str])] = &[
            ("Hola, ¿qué tal? Bien. Y tú.", &["Hola, ¿qué tal?", "Bien.", "Y tú."]),
            ("El build falló. ¡Otra vez! Abre el log.", &["El build falló.", "¡Otra vez!", "Abre el log."]),
            ("It works. Does it? Yes!", &["It works.", "Does it?", "Yes!"]),
            ("¿Ejecuto git push? Puedes aprobarlo o denegarlo.", &["¿Ejecuto git push?", "Puedes aprobarlo o denegarlo."]),
            ("Bueno… ya veremos. Fin.", &["Bueno…", "ya veremos.", "Fin."]),
            ("¿De verdad?! Sí.", &["¿De verdad?!", "Sí."]),
            ("Primera línea.\nSegunda línea.\n", &["Primera línea.", "Segunda línea."]),
            ("Un párrafo\n\nOtro párrafo", &["Un párrafo", "Otro párrafo"]),
        ];
        for (input, want) in cases {
            assert_eq!(cut(input), *want, "{input:?}");
        }
    }

    #[test]
    fn a_stop_inside_a_number_name_or_version_is_not_a_sentence_end() {
        let cases: &[(&str, &[&str])] = &[
            ("Subió 3.5 puntos. Fin.", &["Subió 3.5 puntos.", "Fin."]),
            ("Mira notes.md y w1:p2 en v0.1.2. Vale.", &["Mira notes.md y w1:p2 en v0.1.2.", "Vale."]),
            ("La rama voice-brain.2 está limpia. Ya.", &["La rama voice-brain.2 está limpia.", "Ya."]),
            ("Cuesta 1.234,50 euros. Caro.", &["Cuesta 1.234,50 euros.", "Caro."]),
        ];
        for (input, want) in cases {
            assert_eq!(cut(input), *want, "{input:?}");
        }
    }

    #[test]
    fn an_abbreviation_does_not_end_a_sentence() {
        let cases: &[(&str, &[&str])] = &[
            ("Uso p. ej. esto. Ya está.", &["Uso p. ej. esto.", "Ya está."]),
            ("The tool, e.g. the git one, works. Done.", &["The tool, e.g. the git one, works.", "Done."]),
            ("Etc. Y ya.", &["Etc. Y ya."]),
            ("I like it, i.e. a lot. Fine.", &["I like it, i.e. a lot.", "Fine."]),
        ];
        for (input, want) in cases {
            assert_eq!(cut(input), *want, "{input:?}");
        }
    }

    #[test]
    fn markdown_is_taken_out_before_it_is_spoken() {
        let cases: &[(&str, &[&str])] = &[
            ("**Hecho.** Ya está.", &["Hecho.", "Ya está."]),
            ("El **push** falló. Nada más.", &["El push falló.", "Nada más."]),
            ("La rama `main` está limpia.", &["La rama main está limpia."]),
            ("- primer punto. - segundo punto.", &["primer punto.", "segundo punto."]),
            ("# Resumen\nEl build está rojo.", &["Resumen", "El build está rojo."]),
            ("Mira [la guía](https://example.com/x) primero.", &["Mira la guía primero."]),
            ("```\ncargo test\n```\nTodo verde.", &["Todo verde."]),
            ("Un nombre snake_case queda.", &["Un nombre snake_case queda."]),
            ("## Nada que decir", &["Nada que decir"]),
        ];
        for (input, want) in cases {
            assert_eq!(cut(input), *want, "{input:?}");
        }
    }

    #[test]
    fn a_sentence_split_across_many_small_deltas_arrives_once() {
        let mut cutter = SentenceCutter::new();
        let mut said = Vec::new();
        for delta in ["Hola", ", ¿", "qué", " tal", "?", " Bien", ".", " Y", " tú", "."] {
            said.extend(cutter.push(delta));
        }
        assert_eq!(said, ["Hola, ¿qué tal?", "Bien."], "the last sentence waits for its terminator");
        assert_eq!(cutter.finish(), Some("Y tú.".to_owned()));
    }

    #[test]
    fn a_decimal_split_across_deltas_is_not_cut() {
        let mut cutter = SentenceCutter::new();
        let mut said = cutter.push("Subió 3");
        said.extend(cutter.push("."));
        said.extend(cutter.push("5 puestos"));
        said.extend(cutter.push("."));
        assert!(said.is_empty(), "no terminator is followed by a space yet");
        assert_eq!(cutter.finish(), Some("Subió 3.5 puestos.".to_owned()));
    }

    #[test]
    fn nothing_empty_or_markdown_only_is_ever_spoken() {
        let mut cutter = SentenceCutter::new();
        assert!(cutter.push("**").is_empty());
        assert!(cutter.push("  ").is_empty());
        assert_eq!(cutter.push("...\n"), Vec::<String>::new());
        assert_eq!(cutter.finish(), None);
    }
}
