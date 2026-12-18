use granit_parser::{Event, Parser};

use crate::ContentError;

// 保留标量的原始文本（包括数字、布尔值），不构造整棵 YAML 树，也不展开别名。
pub(super) fn lines(
    text: &str,
    mut emit: impl FnMut(&str) -> Result<(), ContentError>,
) -> Result<(), ContentError> {
    let options = granit_parser::options! { emit_comments: false };
    let mut events = Parser::new_from_str_with_options(text, options);
    let mut next = || {
        events
            .next()
            .ok_or(ContentError)?
            .map(|(event, _)| event)
            .map_err(|_| ContentError)
    };
    if !matches!(next()?, Event::StreamStart { .. })
        || !matches!(next()?, Event::DocumentStart { .. })
        || !matches!(next()?, Event::MappingStart { .. })
    {
        return Err(ContentError);
    }
    let mut found = false;
    loop {
        match next()? {
            Event::MappingEnd { .. } => break,
            Event::Scalar { value, .. } if matches!(value.as_ref(), "payload" | "rules") => {
                if found || !matches!(next()?, Event::SequenceStart { .. }) {
                    return Err(ContentError);
                }
                found = true;
                loop {
                    match next()? {
                        Event::SequenceEnd { .. } => break,
                        Event::Scalar { value, .. } => emit(&value)?,
                        _ => return Err(ContentError),
                    }
                }
            }
            key => {
                skip_node(key, &mut next)?;
                skip_node(next()?, &mut next)?;
            }
        }
    }
    if !found
        || !matches!(next()?, Event::DocumentEnd { .. })
        || !matches!(next()?, Event::StreamEnd { .. })
    {
        return Err(ContentError);
    }
    Ok(())
}

fn skip_node<'a>(
    first: Event<'a>,
    next: &mut impl FnMut() -> Result<Event<'a>, ContentError>,
) -> Result<(), ContentError> {
    let mut depth = 0;
    let mut event = first;
    loop {
        match event {
            Event::MappingStart { .. } | Event::SequenceStart { .. } => depth += 1,
            Event::MappingEnd { .. } | Event::SequenceEnd { .. } => depth -= 1,
            Event::Scalar { .. } | Event::Alias { .. } => {}
            _ => return Err(ContentError),
        }
        if depth == 0 {
            return Ok(());
        }
        event = next()?;
    }
}
