//! Opt-in, per-file cache of parsed counters. Pricing, filtering and cross-file
//! deduplication still happen on every report. Never persist source lines.
use serde::{Serialize, de::DeserializeOwned};
use std::{
    fs,
    hash::{DefaultHasher, Hash, Hasher},
    io::Write,
    path::Path,
    sync::atomic::{AtomicU64, Ordering},
};

fn hash(value: impl Hash) -> u64 {
    let mut state = DefaultHasher::new();
    value.hash(&mut state);
    state.finish()
}

fn stamp(path: &Path) -> Option<u64> {
    let m = fs::metadata(path).ok()?;
    let mut state = DefaultHasher::new();
    (m.len(), m.modified().ok()?).hash(&mut state);
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        (m.dev(), m.ino(), m.ctime(), m.ctime_nsec()).hash(&mut state);
    }
    Some(state.finish())
}

pub(super) fn scan<T: Serialize + DeserializeOwned>(
    path: &Path,
    kind: &str,
    read: impl FnOnce() -> Option<Vec<T>>,
) -> Option<Vec<T>> {
    let root = std::env::var_os("AGENT_BURN_SCAN_CACHE");
    let root = root.as_deref().map(Path::new).filter(|p| p.is_absolute());
    cached(path, root, kind, read)
}

fn cached<T: Serialize + DeserializeOwned>(
    path: &Path,
    root: Option<&Path>,
    kind: &str,
    read: impl FnOnce() -> Option<Vec<T>>,
) -> Option<Vec<T>> {
    let Some(root) = root else { return read() };
    let Some(before) = stamp(path) else {
        return read();
    };
    let key = hash((path, kind));
    let target = root.join(format!("{key:016x}.v1"));
    if let Ok(bytes) = fs::read(&target)
        && let Some((header, body)) = bytes.split_at_checked(16)
        && header[..8] == before.to_le_bytes()
        && header[8..] == hash(body).to_le_bytes()
        && let Ok(rows) = serde_json::from_slice(body)
        && stamp(path) == Some(before)
    {
        return Some(rows);
    }
    let rows = read()?;
    if stamp(path) == Some(before)
        && let Ok(body) = serde_json::to_vec(&rows)
    {
        let _ = publish(root, &target, before, &body);
    }
    Some(rows)
}

fn publish(root: &Path, path: &Path, stamp: u64, body: &[u8]) -> std::io::Result<()> {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let mut dir = fs::DirBuilder::new();
    dir.recursive(true);
    let mut opts = fs::OpenOptions::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
        dir.mode(0o700);
        opts.mode(0o600);
    }
    dir.create(root)?;
    let tmp = root.join(format!(
        ".{}-{}.tmp",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    let mut file = opts.write(true).create_new(true).open(&tmp)?;
    let result = (|| {
        file.write_all(&stamp.to_le_bytes())?;
        file.write_all(&hash(body).to_le_bytes())?;
        file.write_all(body)?;
        drop(file);
        fs::rename(&tmp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result
}

pub(super) fn worker_count(files: usize) -> usize {
    let cores = std::thread::available_parallelism()
        .map(usize::from)
        .unwrap_or(1);
    let limit = if enabled() { 4 } else { cores };
    cores.min(limit).min(files)
}
pub(super) fn enabled() -> bool {
    std::env::var_os("AGENT_BURN_SCAN_CACHE").is_some_and(|p| Path::new(&p).is_absolute())
}
#[cfg(test)]
mod tests {
    use super::*;
    use agent_burn_test_support::Fixture;

    #[test]
    fn reuse_then_rescan_changed_or_corrupt_file() {
        let f = Fixture::new();
        let file = f.write_file("usage", "abc");
        let cache = f.path("cache");
        let read = || cached(&file, Some(&cache), "usage", || fs::read(&file).ok());
        assert_eq!(read().unwrap(), b"abc");
        let hit: Vec<u8> =
            cached::<u8>(&file, Some(&cache), "usage", || panic!("cache miss")).unwrap();
        assert_eq!(hit, b"abc");
        assert_eq!(
            cached(&file, Some(&cache), "other", || Some(vec![4])),
            Some(vec![4])
        );
        fs::write(&file, b"abcd").unwrap();
        assert_eq!(read().unwrap(), b"abcd");
        for item in fs::read_dir(&cache).unwrap() {
            fs::write(item.unwrap().path(), b"bad").unwrap();
        }
        assert_eq!(read().unwrap(), b"abcd");
        fs::remove_file(&file).unwrap();
        assert_eq!(read(), None);
    }

    #[test]
    fn never_store_a_racing_or_failed_read() {
        let f = Fixture::new();
        let file = f.write_file("usage", "1");
        let cache = f.path("cache");
        let result = cached(&file, Some(&cache), "usage", || {
            fs::write(&file, "12").unwrap();
            Some(vec![1])
        });
        assert_eq!(result, Some(vec![1]));
        assert_eq!(cached::<i32>(&file, Some(&cache), "usage", || None), None);
        assert_eq!(
            cached(&file, Some(&cache), "usage", || Some(vec![2])),
            Some(vec![2])
        );
    }
}
