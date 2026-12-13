use smallvec::SmallVec;
use std::io::{self, BufRead};

pub(crate) type FxHashMap<K, V> = rustc_hash::FxHashMap<K, V>;
pub(crate) type FxHashSet<T> = rustc_hash::FxHashSet<T>;
pub(crate) type SmallIndexVec = SmallVec<[usize; 1]>;

pub(crate) fn byte_lines(
    mut reader: impl BufRead,
    mut visit: impl FnMut(&[u8]) -> Option<()>,
) -> io::Result<()> {
    let mut line = Vec::new();
    loop {
        line.clear();
        if reader.read_until(b'\n', &mut line)? == 0 {
            return Ok(());
        }
        visit(line.strip_suffix(b"\n").unwrap_or(&line)).ok_or(io::ErrorKind::InvalidData)?;
    }
}

pub(crate) fn suffix_string(value: &str, suffix: &str) -> String {
    let mut output = String::with_capacity(value.len() + suffix.len());
    output.push_str(value);
    output.push_str(suffix);
    output
}

#[cfg(test)]
mod tests {
    use super::{byte_lines, suffix_string};

    #[test]
    fn byte_lines_returns_newline_delimited_slices() {
        let mut lines = Vec::new();
        byte_lines(&b"one\ntwo\nthree"[..], |line| {
            lines.push(line.to_vec());
            Some(())
        })
        .unwrap();

        assert_eq!(
            lines,
            [b"one".as_slice(), b"two".as_slice(), b"three".as_slice()]
        );
    }

    #[test]
    fn suffix_string_builds_without_formatting() {
        assert_eq!(
            suffix_string("claude-sonnet-4", "-fast"),
            "claude-sonnet-4-fast"
        );
    }
}
