//! Request secrets, matched to `PrivacyShield.scrub_request` and `secret_text.mask_values`.
//! A hit refuses the whole request before any socket write. Screen-area rules are not used here.

/// True when this request must stay on this computer.
pub fn blocks(text: &str) -> bool {
    let folded = fold(text);
    let chars: Vec<char> = folded.chars().collect();
    if identifier_hit(&chars) || card_hit(&chars) {
        return true;
    }
    mask_hits(&folded)
}

fn fold(text: &str) -> String {
    let mut out = String::new();
    for ch in text.chars() {
        if is_format(ch) {
            continue;
        }
        // NFKC for the fullwidth forms the shared cases use. Devanagari digits stay Devanagari.
        if ('\u{FF01}'..='\u{FF5E}').contains(&ch) {
            if let Some(mapped) = char::from_u32(ch as u32 - 0xFEE0) {
                out.push(mapped);
                continue;
            }
        }
        out.push(ch);
    }
    out
}

fn is_format(ch: char) -> bool {
    matches!(ch,
        '\u{00AD}' | '\u{061C}' | '\u{06DD}' | '\u{070F}' | '\u{180E}' | '\u{FEFF}'
    ) || ('\u{0600}'..='\u{0605}').contains(&ch)
        || ('\u{200B}'..='\u{200F}').contains(&ch)
        || ('\u{202A}'..='\u{202E}').contains(&ch)
        || ('\u{2060}'..='\u{2064}').contains(&ch)
        || ('\u{2066}'..='\u{206F}').contains(&ch)
        || ('\u{FFF9}'..='\u{FFFB}').contains(&ch)
        || ('\u{E0000}'..='\u{E007F}').contains(&ch)
}

fn is_digit(ch: char) -> bool {
    // Python `\d` is Unicode category Nd. Fullwidth digits are also folded to ASCII.
    const RANGES: &[(char, char)] = &[
        ('\u{0030}', '\u{0039}'),
        ('\u{0660}', '\u{0669}'),
        ('\u{06F0}', '\u{06F9}'),
        ('\u{07C0}', '\u{07C9}'),
        ('\u{0966}', '\u{096F}'),
        ('\u{09E6}', '\u{09EF}'),
        ('\u{0A66}', '\u{0A6F}'),
        ('\u{0AE6}', '\u{0AEF}'),
        ('\u{0B66}', '\u{0B6F}'),
        ('\u{0BE6}', '\u{0BEF}'),
        ('\u{0C66}', '\u{0C6F}'),
        ('\u{0CE6}', '\u{0CEF}'),
        ('\u{0D66}', '\u{0D6F}'),
        ('\u{0DE6}', '\u{0DEF}'),
        ('\u{0E50}', '\u{0E59}'),
        ('\u{0ED0}', '\u{0ED9}'),
        ('\u{0F20}', '\u{0F29}'),
        ('\u{1040}', '\u{1049}'),
        ('\u{1090}', '\u{1099}'),
        ('\u{17E0}', '\u{17E9}'),
        ('\u{1810}', '\u{1819}'),
        ('\u{1946}', '\u{194F}'),
        ('\u{19D0}', '\u{19D9}'),
        ('\u{1A80}', '\u{1A89}'),
        ('\u{1A90}', '\u{1A99}'),
        ('\u{1B50}', '\u{1B59}'),
        ('\u{1BB0}', '\u{1BB9}'),
        ('\u{1C40}', '\u{1C49}'),
        ('\u{1C50}', '\u{1C59}'),
        ('\u{A620}', '\u{A629}'),
        ('\u{A8D0}', '\u{A8D9}'),
        ('\u{A900}', '\u{A909}'),
        ('\u{A9D0}', '\u{A9D9}'),
        ('\u{A9F0}', '\u{A9F9}'),
        ('\u{AA50}', '\u{AA59}'),
        ('\u{ABF0}', '\u{ABF9}'),
        ('\u{FF10}', '\u{FF19}'),
        ('\u{104A0}', '\u{104A9}'),
        ('\u{10D30}', '\u{10D39}'),
        ('\u{11066}', '\u{1106F}'),
        ('\u{110F0}', '\u{110F9}'),
        ('\u{11136}', '\u{1113F}'),
        ('\u{111D0}', '\u{111D9}'),
        ('\u{112F0}', '\u{112F9}'),
        ('\u{11450}', '\u{11459}'),
        ('\u{114D0}', '\u{114D9}'),
        ('\u{11650}', '\u{11659}'),
        ('\u{116C0}', '\u{116C9}'),
        ('\u{11730}', '\u{11739}'),
        ('\u{118E0}', '\u{118E9}'),
        ('\u{11950}', '\u{11959}'),
        ('\u{11C50}', '\u{11C59}'),
        ('\u{11D50}', '\u{11D59}'),
        ('\u{11DA0}', '\u{11DA9}'),
        ('\u{11F50}', '\u{11F59}'),
        ('\u{16A60}', '\u{16A69}'),
        ('\u{16AC0}', '\u{16AC9}'),
        ('\u{16B50}', '\u{16B59}'),
        ('\u{1D7CE}', '\u{1D7FF}'),
        ('\u{1E140}', '\u{1E149}'),
        ('\u{1E2F0}', '\u{1E2F9}'),
        ('\u{1E4F0}', '\u{1E4F9}'),
        ('\u{1E950}', '\u{1E959}'),
        ('\u{1FBF0}', '\u{1FBF9}'),
    ];
    RANGES.iter().any(|(start, end)| (*start..=*end).contains(&ch))
}

fn is_letter_or_digit(ch: char) -> bool {
    ch.is_alphabetic() || is_digit(ch)
}

fn is_word(ch: char) -> bool {
    ch == '_' || is_letter_or_digit(ch)
}

fn boundary_at(chars: &[char], index: usize) -> bool {
    let prev = index > 0 && is_word(chars[index - 1]);
    let here = index < chars.len() && is_word(chars[index]);
    prev != here
}

fn mask_hits(folded: &str) -> bool {
    let lines: Vec<Vec<char>> = split_keep(folded);
    let sources: Vec<Vec<char>> = lines.iter().map(|line| pin_command(ordinary(line))).collect();
    let contexts: Vec<bool> = sources.iter().map(|line| context_at(line).is_some()).collect();
    let mut following = 0usize;
    for (index, line) in lines.iter().enumerate() {
        if line.iter().all(|ch| ch.is_whitespace()) {
            following = 0;
        }
        let mut spans: Vec<(usize, usize)> = provider_spans(line);
        if following > 0 {
            let start = line.iter().take_while(|ch| ch.is_whitespace()).count();
            let end = line.len() - line.iter().rev().take_while(|ch| ch.is_whitespace()).count();
            spans.push((start, end));
            following -= 1;
        }
        if contexts[index.saturating_sub(1)..=(index + 1).min(contexts.len() - 1)]
            .iter()
            .any(|flag| *flag)
        {
            spans.extend(number_spans(line));
        }
        let source = &sources[index];
        for secret in [true, false] {
            let mut from = 0;
            while let Some((start, end)) = if secret {
                secret_at(&source[from..]).map(|(a, b)| (from + a, from + b))
            } else {
                context_at(&source[from..]).map(|(a, b)| (from + a, from + b))
            } {
                from = end;
                if secret && line[..start].iter().all(|ch| ch.is_whitespace()) {
                    let suffix: String = line[end..]
                        .iter()
                        .collect::<String>()
                        .trim_matches(|ch| matches!(ch, ' ' | ':' | '=' | '#' | '\t' | '\r' | '\n'))
                        .to_string();
                    if suffix.is_empty() || suffix.eq_ignore_ascii_case("(current)") {
                        let word: String = line[start..end].iter().collect();
                        let folded_word = word.to_lowercase();
                        following = if folded_word.ends_with("codes")
                            || folded_word.ends_with("passwords")
                            || folded_word.ends_with("secret")
                        {
                            5
                        } else {
                            1
                        };
                    }
                }
                if let Some((value_start, _)) = value_at(line, end, secret) {
                    spans.push(value_start);
                }
            }
        }
        if span_hit(&spans) {
            return true;
        }
    }
    false
}

fn span_hit(spans: &[(usize, usize)]) -> bool {
    let mut ordered = spans.to_vec();
    ordered.sort_by_key(|span| span.0);
    let mut cursor = 0;
    for (start, end) in ordered {
        if start >= cursor {
            return true;
        }
        cursor = cursor.max(end);
    }
    false
}

fn split_keep(text: &str) -> Vec<Vec<char>> {
    if text.is_empty() {
        return vec![Vec::new()];
    }
    let mut lines = Vec::new();
    let mut current = Vec::new();
    for ch in text.chars() {
        current.push(ch);
        if ch == '\n' {
            lines.push(std::mem::take(&mut current));
        }
    }
    if !current.is_empty() {
        lines.push(current);
    }
    lines
}

fn ordinary(line: &[char]) -> Vec<char> {
    let mut out = line.to_vec();
    let patterns: &[fn(&[char], usize) -> Option<usize>] = &[
        match_pin_or_zip_digits,
        match_place_code,
        match_code_review,
        match_pin_tab,
        match_code_year_review,
    ];
    let mut index = 0;
    while index < out.len() {
        let mut found = None;
        for pattern in patterns {
            if let Some(end) = pattern(&out, index) {
                found = Some(end);
                break;
            }
        }
        if let Some(end) = found {
            for slot in &mut out[index..end] {
                *slot = ' ';
            }
            index = end;
        } else {
            index += 1;
        }
    }
    out
}

fn pin_command(mut line: Vec<char>) -> Vec<char> {
    let mut index = 0;
    while index < line.len() {
        if let Some(end) = match_phrase(&line, index, &["pin"], &["board", "this"]) {
            for slot in &mut line[index..end] {
                *slot = ' ';
            }
            index = end;
        } else {
            index += 1;
        }
    }
    line
}

fn match_pin_or_zip_digits(chars: &[char], index: usize) -> Option<usize> {
    if !boundary_at(chars, index) {
        return None;
    }
    let mut end = None;
    if let Some(after) = eat_ci(chars, index, "pin") {
        if let Some(after) = eat_spaces(chars, after, true) {
            if let Some(after) = eat_ci(chars, after, "code") {
                end = Some(after);
            }
        }
    }
    if end.is_none() {
        if let Some(after) = eat_ci(chars, index, "पिन") {
            if let Some(after) = eat_spaces(chars, after, false) {
                if let Some(after) = eat_ci(chars, after, "कोड") {
                    end = Some(after);
                }
            }
        }
    }
    if end.is_none() {
        if let Some(after) = eat_ci(chars, index, "zip") {
            let after_code = eat_spaces(chars, after, false)
                .and_then(|next| eat_ci(chars, next, "code"))
                .unwrap_or(after);
            end = Some(after_code);
        }
    }
    let after = end?;
    let after = eat_spaces(chars, after, false)?;
    let after = eat_digits(chars, after, 6)?;
    if after != chars.len() && is_word(chars[after]) {
        return None;
    }
    Some(after)
}

fn match_place_code(chars: &[char], index: usize) -> Option<usize> {
    if !boundary_at(chars, index) {
        return None;
    }
    let after = eat_ci(chars, index, "zip")
        .or_else(|| eat_ci(chars, index, "postal"))
        .or_else(|| eat_ci(chars, index, "area"))?;
    let after = eat_spaces(chars, after, false)?;
    let after = eat_ci(chars, after, "code")?;
    if after != chars.len() && is_word(chars[after]) {
        return None;
    }
    Some(after)
}

fn match_code_review(chars: &[char], index: usize) -> Option<usize> {
    if !boundary_at(chars, index) {
        return None;
    }
    let after = eat_ci(chars, index, "code")?;
    let after = eat_spaces(chars, after, false)?;
    if let Some(after) = eat_ci(chars, after, "review") {
        if after == chars.len() || !is_word(chars[after]) {
            return Some(after);
        }
    }
    let after = eat_ci(chars, after, "of")?;
    let after = eat_spaces(chars, after, false)?;
    let after = eat_ci(chars, after, "conduct")?;
    if after != chars.len() && is_word(chars[after]) {
        return None;
    }
    Some(after)
}

fn match_pin_tab(chars: &[char], index: usize) -> Option<usize> {
    if let Some(end) = match_phrase(chars, index, &["pin"], &["tab"]) {
        return Some(end);
    }
    if !boundary_at(chars, index) {
        return None;
    }
    let after = eat_ci(chars, index, "pin")?;
    let after = eat_spaces(chars, after, false)?;
    let after = eat_ci(chars, after, "to")?;
    let after = eat_spaces(chars, after, false)?;
    let after = eat_ci(chars, after, "top")?;
    if after != chars.len() && is_word(chars[after]) {
        None
    } else {
        Some(after)
    }
}

fn match_phrase(chars: &[char], index: usize, first: &[&str], seconds: &[&str]) -> Option<usize> {
    if !boundary_at(chars, index) {
        return None;
    }
    let after = first.iter().find_map(|word| eat_ci(chars, index, word))?;
    let after = eat_spaces(chars, after, false)?;
    let after = seconds.iter().find_map(|word| eat_ci(chars, after, word))?;
    if after != chars.len() && is_word(chars[after]) {
        return None;
    }
    Some(after)
}

fn match_code_year_review(chars: &[char], index: usize) -> Option<usize> {
    if !boundary_at(chars, index) {
        return None;
    }
    let after = eat_ci(chars, index, "code")?;
    if chars.get(after) != Some(&' ') {
        return None;
    }
    let after = eat_digits(chars, after + 1, 4)?;
    if chars.get(after) != Some(&' ') {
        return None;
    }
    let after = eat_ci(chars, after + 1, "review")?;
    if after != chars.len() && is_word(chars[after]) {
        return None;
    }
    Some(after)
}

fn eat_ci(chars: &[char], index: usize, lit: &str) -> Option<usize> {
    let lit: Vec<char> = lit.chars().collect();
    if index + lit.len() > chars.len() {
        return None;
    }
    if chars[index..index + lit.len()]
        .iter()
        .zip(&lit)
        .all(|(got, want)| got.eq_ignore_ascii_case(want) || *got == *want)
    {
        Some(index + lit.len())
    } else {
        None
    }
}

fn eat_spaces(chars: &[char], index: usize, allow_empty: bool) -> Option<usize> {
    let mut next = index;
    while next < chars.len() && chars[next].is_whitespace() {
        next += 1;
    }
    if next == index && !allow_empty {
        None
    } else {
        Some(next)
    }
}

fn eat_digits(chars: &[char], index: usize, count: usize) -> Option<usize> {
    if index + count > chars.len() {
        return None;
    }
    if chars[index..index + count].iter().all(|ch| is_digit(*ch)) {
        Some(index + count)
    } else {
        None
    }
}

fn secret_at(chars: &[char]) -> Option<(usize, usize)> {
    for index in 0..chars.len() {
        if index > 0 && is_letter_or_digit(chars[index - 1]) {
            continue;
        }
        if let Some(end) = secret_word(chars, index) {
            if end == chars.len() || !is_letter_or_digit(chars[end]) {
                return Some((index, end));
            }
        }
    }
    None
}

fn secret_word(chars: &[char], index: usize) -> Option<usize> {
    const WORDS: [&str; 22] = [
        "passwords",
        "passphrases",
        "passcodes",
        "password",
        "passphrase",
        "passcode",
        "secrets",
        "secret",
        "authorization",
        "bearer",
        "token",
        "cvv",
        "cvc",
        "otp",
        "2fa",
        "पासवर्ड",
        "पासकोड",
        "ओटीपी",
        "सीवीवी",
        "सुरक्षा कोड",
        "सत्यापन कोड",
        "रिकवरी कोड",
    ];
    for word in WORDS {
        if let Some(end) = eat_ci(chars, index, word) {
            return Some(end);
        }
    }
    compound(chars, index, "api", true, &["key"])
        .or_else(|| compound(chars, index, "private", false, &["key"]))
        .or_else(|| compound(chars, index, "one", false, &["time"]))
        .or_else(|| compound(chars, index, "pin", false, &["code"]))
        .or_else(|| {
            const HEADS: [&str; 7] = [
                "authentication",
                "verification",
                "security",
                "recovery",
                "backup",
                "login",
                "access",
            ];
            HEADS.iter().find_map(|head| compound(chars, index, head, false, &["codes", "code"]))
        })
}

fn compound(chars: &[char], index: usize, head: &str, empty_gap: bool, tails: &[&str]) -> Option<usize> {
    let after = eat_ci(chars, index, head)?;
    let mut next = after;
    let mut gap = 0;
    while next < chars.len() && !is_letter_or_digit(chars[next]) {
        next += 1;
        gap += 1;
    }
    if gap == 0 && !empty_gap {
        return None;
    }
    tails.iter().find_map(|tail| eat_ci(chars, next, tail))
}

fn context_at(chars: &[char]) -> Option<(usize, usize)> {
    const WORDS: [&str; 6] = ["codes", "code", "pin", "otp", "कोड", "पिन"];
    // ओटीपी is also a context word. It is longer than otp, so try it first at each index.
    for index in 0..chars.len() {
        if index > 0 && is_letter_or_digit(chars[index - 1]) {
            continue;
        }
        let mut words = vec!["ओटीपी"];
        words.extend(WORDS);
        for word in words {
            if let Some(end) = eat_ci(chars, index, word) {
                if end == chars.len() || !is_letter_or_digit(chars[end]) {
                    return Some((index, end));
                }
            }
        }
    }
    None
}

fn number_spans(chars: &[char]) -> Vec<(usize, usize)> {
    let mut spans = Vec::new();
    let mut index = 0;
    while index < chars.len() {
        if is_digit(chars[index]) && (index == 0 || !is_digit(chars[index - 1])) {
            if let Some(end) = take_number(chars, index) {
                spans.push((index, end));
                index = end;
                continue;
            }
        }
        index += 1;
    }
    spans
}

fn take_number(chars: &[char], start: usize) -> Option<usize> {
    let mut index = start;
    let mut digits = 0;
    while index < chars.len() && digits < 8 {
        if is_digit(chars[index]) {
            digits += 1;
            index += 1;
            continue;
        }
        if digits >= 1 && is_number_sep(chars[index]) {
            let mark = index;
            while index < chars.len() && is_number_sep(chars[index]) {
                index += 1;
            }
            if index < chars.len() && is_digit(chars[index]) && digits < 8 {
                continue;
            }
            index = mark;
            break;
        }
        break;
    }
    if (4..=8).contains(&digits) && (index == chars.len() || !is_digit(chars[index])) {
        Some(index)
    } else {
        None
    }
}

fn is_number_sep(ch: char) -> bool {
    ch.is_whitespace() || matches!(ch, '-' | '\u{2010}' | '\u{2011}' | '\u{2013}' | '\u{2014}')
}

fn provider_spans(chars: &[char]) -> Vec<(usize, usize)> {
    let mut spans = Vec::new();
    let mut index = 0;
    while index < chars.len() {
        if chars[index].eq_ignore_ascii_case(&'G')
            && (index == 0 || !is_word(chars[index - 1]))
            && matches!(chars.get(index + 1), Some('-' | ' '))
        {
            let digits = index + 2;
            if digits + 6 <= chars.len()
                && chars[digits..digits + 6].iter().all(|ch| is_digit(*ch))
                && (digits + 6 == chars.len() || !is_digit(chars[digits + 6]))
            {
                spans.push((index, digits + 6));
                index = digits + 6;
                continue;
            }
        }
        index += 1;
    }
    spans
}

/// Returns the value span when the tail after a keyword should be withheld.
fn value_at(chars: &[char], from: usize, secret: bool) -> Option<((usize, usize), bool)> {
    let mut index = from;
    while index < chars.len() && chars[index].is_whitespace() {
        index += 1;
    }
    let mut link = false;
    if index < chars.len() && matches!(chars[index], ':' | '=') {
        link = true;
        index += 1;
    } else if let Some(after) = link_word(chars, index) {
        link = true;
        index = after;
        while index < chars.len() && chars[index].is_whitespace() {
            index += 1;
        }
        if index < chars.len() && matches!(chars[index], ':' | '=') {
            index += 1;
        }
    }
    while index < chars.len() && chars[index].is_whitespace() {
        index += 1;
    }
    if index >= chars.len() {
        return None;
    }
    let start = index;
    let token_end = quoted(chars, index).unwrap_or_else(|| bare_token(chars, index));
    if token_end == start {
        return None;
    }
    let token = &chars[start..token_end];
    let quoted = matches!(token.first(), Some('"' | '\'' | '“'));
    let sensitive = secret && (token.iter().any(|ch| is_digit(*ch)) || token.first() == Some(&'<'));
    if link || quoted || sensitive {
        Some(((start, token_end), true))
    } else {
        None
    }
}

fn link_word(chars: &[char], index: usize) -> Option<usize> {
    for word in ["is", "hai", "है"] {
        if let Some(after) = eat_ci(chars, index, word) {
            let ok = after == chars.len()
                || chars[after].is_whitespace()
                || matches!(chars[after], ':' | '=');
            // The next character must not continue the word (`issue`, `haiti`).
            if ok && (after == chars.len() || !is_letter_or_digit(chars[after])) {
                return Some(after);
            }
        }
    }
    None
}

fn quoted(chars: &[char], index: usize) -> Option<usize> {
    let open = chars[index];
    let close = match open {
        '"' => '"',
        '\'' => '\'',
        '“' => '”',
        _ => return None,
    };
    let mut next = index + 1;
    while next < chars.len() && chars[next] != close {
        next += 1;
    }
    if next < chars.len() && chars[next] == close {
        Some(next + 1)
    } else {
        None
    }
}

fn bare_token(chars: &[char], index: usize) -> usize {
    let mut next = index;
    while next < chars.len() && !chars[next].is_whitespace() && !matches!(chars[next], ',' | ';') {
        next += 1;
    }
    next
}

fn identifier_hit(chars: &[char]) -> bool {
    let text: String = chars.iter().collect();
    // Patterns are ASCII-shaped, so a byte scan of the folded text is enough.
    if find_key(&text, "sk-", 20) || find_github(&text) || find_google(&text) || find_aws(&text) || find_jwt(&text)
    {
        return true;
    }
    if find_ssn(&text) || find_pan(&text) || find_labeled_otp(chars) {
        return true;
    }
    false
}

fn find_key(text: &str, prefix: &str, min_body: usize) -> bool {
    let bytes = text.as_bytes();
    let mut rest = text;
    while let Some(pos) = rest.find(prefix) {
        let abs = text.len() - rest.len() + pos;
        let body = abs + prefix.len();
        let mut len = 0;
        while body + len < bytes.len()
            && (bytes[body + len].is_ascii_alphanumeric() || matches!(bytes[body + len], b'_' | b'-'))
        {
            len += 1;
        }
        let bounded = word_bounded(bytes, abs, body + len);
        if len >= min_body && bounded {
            return true;
        }
        rest = &rest[pos + 1..];
    }
    false
}

fn find_github(text: &str) -> bool {
    for prefix in ["ghp_", "gho_", "ghu_", "ghs_", "ghr_"] {
        if find_key(text, prefix, 20) {
            return true;
        }
    }
    false
}

fn find_google(text: &str) -> bool {
    find_key(text, "AIza", 35)
}

fn find_aws(text: &str) -> bool {
    let bytes = text.as_bytes();
    let mut rest = text;
    while let Some(pos) = rest.find("AKIA") {
        let abs = text.len() - rest.len() + pos;
        let body = abs + 4;
        if body + 16 <= bytes.len()
            && bytes[body..body + 16].iter().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit())
            && word_bounded(bytes, abs, body + 16)
        {
            return true;
        }
        rest = &rest[pos + 1..];
    }
    false
}

fn find_jwt(text: &str) -> bool {
    let bytes = text.as_bytes();
    let mut rest = text;
    while let Some(pos) = rest.find("eyJ") {
        let abs = text.len() - rest.len() + pos;
        if let Some(end) = jwt_end(bytes, abs) {
            if word_bounded(bytes, abs, end) {
                return true;
            }
        }
        rest = &rest[pos + 1..];
    }
    false
}

fn jwt_end(bytes: &[u8], start: usize) -> Option<usize> {
    let mut index = start;
    for segment in 0..3 {
        let part = index;
        while index < bytes.len() && is_b64(bytes[index]) {
            index += 1;
        }
        if index - part < 10 {
            return None;
        }
        if segment < 2 {
            if bytes.get(index) != Some(&b'.') {
                return None;
            }
            index += 1;
        }
    }
    Some(index)
}

fn is_b64(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-'
}

fn find_ssn(text: &str) -> bool {
    let bytes = text.as_bytes();
    let mut index = 0;
    while index + 11 <= bytes.len() {
        let slice = &bytes[index..index + 11];
        if slice[3] == b'-'
            && slice[6] == b'-'
            && slice.iter().enumerate().all(|(pos, byte)| matches!(pos, 3 | 6) || byte.is_ascii_digit())
            && word_bounded(bytes, index, index + 11)
        {
            return true;
        }
        index += 1;
    }
    false
}

fn find_pan(text: &str) -> bool {
    let bytes = text.as_bytes();
    let mut index = 0;
    while index + 10 <= bytes.len() {
        let slice = &bytes[index..index + 10];
        let ok = slice[..5].iter().all(|b| b.is_ascii_uppercase())
            && slice[5..9].iter().all(|b| b.is_ascii_digit())
            && slice[9].is_ascii_uppercase();
        if ok && word_bounded(bytes, index, index + 10) {
            return true;
        }
        index += 1;
    }
    false
}

fn find_labeled_otp(chars: &[char]) -> bool {
    const LABELS: [&str; 4] = ["verification code", "passcode", "otp", "2fa"];
    let mut index = 0;
    while index < chars.len() {
        for label in LABELS {
            if let Some(after) = eat_ci(chars, index, label) {
                let mut sep = 0;
                let mut cursor = after;
                while sep < 6 && cursor < chars.len() && matches!(chars[cursor], ch if ch.is_whitespace() || matches!(ch, '=' | ':' | '#' | '-')) {
                    sep += 1;
                    cursor += 1;
                }
                if (1..=6).contains(&sep) {
                    let mut digits = 0;
                    let mut end = cursor;
                    while digits < 8 && end < chars.len() && is_digit(chars[end]) {
                        digits += 1;
                        end += 1;
                    }
                    if (4..=8).contains(&digits) && (end == chars.len() || !is_letter_or_digit(chars[end])) {
                        let start_ok = index == 0 || !is_word(chars[index - 1]);
                        if start_ok {
                            return true;
                        }
                    }
                }
            }
        }
        index += 1;
    }
    false
}

fn word_bounded(bytes: &[u8], start: usize, end: usize) -> bool {
    let before = start == 0 || !is_ascii_word(bytes[start - 1]);
    let after = end >= bytes.len() || !is_ascii_word(bytes[end]);
    before && after
}

fn is_ascii_word(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'_'
}

fn card_hit(chars: &[char]) -> bool {
    let mut index = 0;
    while index < chars.len() {
        if is_digit(chars[index]) && boundary_at(chars, index) {
            if let Some(end) = card_end(chars, index) {
                let digits: Vec<u32> = chars[index..end].iter().filter_map(|ch| digit_value(*ch)).collect();
                if luhn(&digits) {
                    return true;
                }
            }
        }
        index += 1;
    }
    false
}

fn card_end(chars: &[char], start: usize) -> Option<usize> {
    let mut index = start;
    let mut digits = 0;
    while index < chars.len() && digits < 19 {
        if is_digit(chars[index]) {
            digits += 1;
            index += 1;
            let mut space = index;
            while space < chars.len() && matches!(chars[space], ' ' | '-') {
                space += 1;
            }
            if space < chars.len() && is_digit(chars[space]) && digits < 19 {
                index = space;
                continue;
            }
            break;
        }
        break;
    }
    if (13..=19).contains(&digits) && (index == chars.len() || !is_word(chars[index])) {
        Some(index)
    } else {
        None
    }
}

/// Numeric value of a Unicode decimal digit. ASCII `to_digit` misses the other Nd blocks.
fn digit_value(ch: char) -> Option<u32> {
    if let Some(value) = ch.to_digit(10) {
        return Some(value);
    }
    const RANGES: &[(u32, u32)] = &[
        (0x0660, 0x0669),
        (0x06F0, 0x06F9),
        (0x07C0, 0x07C9),
        (0x0966, 0x096F),
        (0x09E6, 0x09EF),
        (0x0A66, 0x0A6F),
        (0x0AE6, 0x0AEF),
        (0x0B66, 0x0B6F),
        (0x0BE6, 0x0BEF),
        (0x0C66, 0x0C6F),
        (0x0CE6, 0x0CEF),
        (0x0D66, 0x0D6F),
        (0x0DE6, 0x0DEF),
        (0x0E50, 0x0E59),
        (0x0ED0, 0x0ED9),
        (0x0F20, 0x0F29),
        (0x1040, 0x1049),
        (0x1090, 0x1099),
        (0x17E0, 0x17E9),
        (0x1810, 0x1819),
        (0x1946, 0x194F),
        (0x19D0, 0x19D9),
        (0x1A80, 0x1A89),
        (0x1A90, 0x1A99),
        (0x1B50, 0x1B59),
        (0x1BB0, 0x1BB9),
        (0x1C40, 0x1C49),
        (0x1C50, 0x1C59),
        (0xA620, 0xA629),
        (0xA8D0, 0xA8D9),
        (0xA900, 0xA909),
        (0xA9D0, 0xA9D9),
        (0xA9F0, 0xA9F9),
        (0xAA50, 0xAA59),
        (0xABF0, 0xABF9),
        (0xFF10, 0xFF19),
        (0x104A0, 0x104A9),
        (0x10D30, 0x10D39),
        (0x11066, 0x1106F),
        (0x110F0, 0x110F9),
        (0x11136, 0x1113F),
        (0x111D0, 0x111D9),
        (0x112F0, 0x112F9),
        (0x11450, 0x11459),
        (0x114D0, 0x114D9),
        (0x11650, 0x11659),
        (0x116C0, 0x116C9),
        (0x11730, 0x11739),
        (0x118E0, 0x118E9),
        (0x11950, 0x11959),
        (0x11C50, 0x11C59),
        (0x11D50, 0x11D59),
        (0x11DA0, 0x11DA9),
        (0x11F50, 0x11F59),
        (0x16A60, 0x16A69),
        (0x16AC0, 0x16AC9),
        (0x16B50, 0x16B59),
        (0x1E140, 0x1E149),
        (0x1E2F0, 0x1E2F9),
        (0x1E4F0, 0x1E4F9),
        (0x1E950, 0x1E959),
        (0x1FBF0, 0x1FBF9),
    ];
    let code = ch as u32;
    if (0x1D7CE..=0x1D7FF).contains(&code) {
        return Some((code - 0x1D7CE) % 10);
    }
    RANGES.iter().find_map(|(start, end)| (*start..=*end).contains(&code).then(|| code - start))
}

fn luhn(digits: &[u32]) -> bool {
    if !(13..=19).contains(&digits.len()) || digits.iter().any(|value| *value > 9) {
        return false;
    }
    let mut total = 0;
    for (offset, value) in digits.iter().rev().enumerate() {
        let mut value = *value;
        if offset % 2 == 1 {
            value *= 2;
            if value > 9 {
                value -= 9;
            }
        }
        total += value;
    }
    total % 10 == 0
}
