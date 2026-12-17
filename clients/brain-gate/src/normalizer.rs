//! Unicode zero-width, control-char, and Cyrillic/Greek homoglyph normalizer.
//! Prevents adversaries from bypassing safety rules using zero-width joiners or lookalike characters.

pub fn normalize_for_inspection(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut prev_space = false;

    for ch in input.chars() {
        // Strip zero-width & format control characters used to split tokens
        if matches!(
            ch,
            '\u{200B}'..='\u{200F}'
                | '\u{202A}'..='\u{202E}'
                | '\u{2060}'..='\u{206F}'
                | '\u{FEFF}'
                | '\u{00AD}'
        ) {
            continue;
        }

        // Map common Cyrillic/Greek/fullwidth confusables to ASCII equivalents
        let mapped = match ch {
            '\u{0430}' | '\u{0410}' => 'a', // Cyrillic a/A
            '\u{0435}' | '\u{0415}' => 'e', // Cyrillic e/E
            '\u{043E}' | '\u{041E}' => 'o', // Cyrillic o/O
            '\u{0440}' | '\u{0420}' => 'p', // Cyrillic r/P
            '\u{0441}' | '\u{0421}' => 'c', // Cyrillic s/C
            '\u{0443}' | '\u{0423}' => 'y', // Cyrillic u/Y
            '\u{0445}' | '\u{0425}' => 'x', // Cyrillic kh/X
            '\u{0456}' | '\u{0406}' => 'i', // Cyrillic i
            '\u{03BF}' | '\u{039F}' => 'o', // Greek omicron
            '\u{FF01}'..='\u{FF5E}' => char::from_u32((ch as u32) - 0xFEE0).unwrap_or(ch),
            _ => ch,
        };

        if mapped.is_whitespace() {
            if !prev_space && !out.is_empty() {
                out.push(' ');
                prev_space = true;
            }
        } else {
            for lc in mapped.to_lowercase() {
                out.push(lc);
            }
            prev_space = false;
        }
    }

    if out.ends_with(' ') {
        out.pop();
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizer_strips_zero_width_and_maps_homoglyphs() {
        let sneaky = "sud\u{043E}\u{200B}   rm  -rf /";
        assert_eq!(normalize_for_inspection(sneaky), "sudo rm -rf /");
    }
}
