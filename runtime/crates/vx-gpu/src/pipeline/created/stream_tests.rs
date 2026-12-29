//! The shader store read as a stream ([`StoredCatalog`]) against the whole
//! file in memory.

use super::registration_tests::TestDir;
use super::*;

/// Gives at most `step` bytes a read, interrupted before each, then an error
/// in place of the byte at `fail_at`.
struct Trickle<'a> {
    bytes: &'a [u8],
    at: usize,
    step: usize,
    interrupted: bool,
    fail_at: Option<usize>,
}

impl<'a> Trickle<'a> {
    fn new(bytes: &'a [u8], step: usize) -> Self {
        Self {
            bytes,
            at: 0,
            step,
            interrupted: false,
            fail_at: None,
        }
    }
}

impl Read for Trickle<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.interrupted = !self.interrupted;
        if self.interrupted {
            return Err(io::ErrorKind::Interrupted.into());
        }
        let end = self.fail_at.unwrap_or(self.bytes.len());
        if self.fail_at == Some(self.at) {
            return Err(io::Error::other("injected read failure"));
        }
        let n = buf.len().min(self.step).min(end - self.at);
        buf[..n].copy_from_slice(&self.bytes[self.at..self.at + n]);
        self.at += n;
        Ok(n)
    }
}

fn store(containers: &[&[u8]]) -> Vec<u8> {
    let mut out = Vec::new();
    write_records(&mut out, 0, SHADERS_TAG, containers.iter().copied()).unwrap();
    out
}

fn short(container: &[u8]) -> u64 {
    short_hash(blake3::hash(container))
}

fn fingerprint(bytes: &[u8]) -> FileFingerprint {
    FileFingerprint::Present {
        len: bytes.len() as u64,
        hash: blake3::hash(bytes),
    }
}

/// The stream read has the boundary, hashes, containers and fingerprint of
/// the whole file's bytes.
fn check(bytes: &[u8], read: &StoredCatalog) {
    let mut containers = FxHashMap::default();
    let whole = visit_shaders(bytes, |full, container| {
        containers.insert(short_hash(full), (full, container));
    });
    assert_eq!(read.whole, whole);
    assert_eq!(read.fingerprint, fingerprint(bytes));
    assert_eq!(
        read.hashes,
        containers
            .values()
            .map(|(full, _)| full.to_hex()[..16].to_owned())
            .collect::<HashSet<_>>()
    );
    assert_eq!(read.shaders.0.len(), containers.len());
    for (short, (full, container, held)) in &read.shaders.0 {
        assert_eq!((*full, &**container), containers[short]);
        assert!(held.is_none());
    }
}

#[test]
fn a_store_cut_anywhere_reads_as_its_whole_bytes_do() {
    // An empty container, one twice, and lengths on both sides of the others.
    let file = store(&[
        b"stream a",
        b"",
        b"a longer streamed container",
        b"stream a",
        b"c",
    ]);
    for cut in 0..=file.len() {
        let bytes = &file[..cut];
        for step in [1, 5, usize::MAX] {
            let input = Trickle::new(bytes, step);
            check(
                bytes,
                &StoredCatalog::read(input, cut as u64, true, |_| true).unwrap(),
            );
        }
    }
    check(
        b"NOTATAG1\x01\0\0\0\x07",
        &StoredCatalog::read(&b"NOTATAG1\x01\0\0\0\x07"[..], 13, true, |_| true).unwrap(),
    );
}

#[test]
fn skipping_fingerprints_cannot_validate_even_an_empty_save_index() {
    let dir = TestDir::new();
    let read = visit_catalog(&dir.0, false, Arc::new).unwrap();
    assert_eq!(read.without_shader, 0);
    assert!(!Disk::seeded(&dir.0, read).unwrap().still_seeded(&dir.0));
}

#[test]
fn preparation_keeps_only_wanted_whole_containers_at_every_cut() {
    let (a, b) = (b"wanted a", b"wanted b");
    let file = store(&[a, b"extra", b]);
    let wanted = [short(a), short(b)];
    for cut in 0..=file.len() {
        let bytes = &file[..cut];
        let read = StoredCatalog::read(Trickle::new(bytes, 3), cut as u64, false, |hash| {
            wanted.contains(&hash)
        })
        .unwrap();
        let mut expected = FxHashMap::default();
        let whole = visit_shaders(bytes, |full, container| {
            let key = short_hash(full);
            if wanted.contains(&key) {
                expected.insert(key, (full, container));
            }
        });
        assert_eq!(read.whole, whole);
        assert_eq!(read.hashes.capacity(), 0);
        assert_eq!(read.fingerprint, FileFingerprint::Skipped);
        assert_eq!(read.shaders.0.len(), expected.len());
        for (key, (full, container, _)) in &read.shaders.0 {
            assert_eq!((*full, &**container), expected[key]);
        }
    }
}

#[test]
fn skipping_a_container_at_the_buffer_edge_preserves_both_neighbors() {
    let first = b"first";
    let last = b"last";
    let skipped = vec![7; CATALOG_BUFFER_CAPACITY - SHADERS_TAG.len() - 8 - first.len()];
    let file = store(&[first, &skipped, b"", last]);
    let unwanted = short(&skipped);
    // The skipped payload ends exactly at the buffer edge or one byte past it.
    for step in [CATALOG_BUFFER_CAPACITY, CATALOG_BUFFER_CAPACITY - 1] {
        let input = Trickle::new(&file, step);
        let read =
            StoredCatalog::read(input, file.len() as u64, false, |hash| hash != unwanted).unwrap();
        assert_eq!(read.whole, file.len() as u64);
        assert_eq!(read.shaders.0.len(), 3);
        for bytes in [first.as_slice(), b"", last] {
            let (full, held, _) = &read.shaders.0[&short(bytes)];
            assert_eq!((*full, &**held), (blake3::hash(bytes), bytes));
        }
    }
}

#[test]
fn containers_larger_than_the_read_buffer_read_whole() {
    let sizes = [
        CATALOG_BUFFER_CAPACITY - 1,
        CATALOG_BUFFER_CAPACITY,
        3 * CATALOG_BUFFER_CAPACITY + 7,
        12,
    ];
    let containers: Vec<Vec<u8>> = sizes
        .iter()
        .enumerate()
        .map(|(i, &n)| (0..n).map(|b| (b * 31 + i) as u8).collect())
        .collect();
    let file = store(&containers.iter().map(Vec::as_slice).collect::<Vec<_>>());
    for bytes in [&file[..], &file[..file.len() - 1]] {
        for step in [4093, usize::MAX] {
            let input = Trickle::new(bytes, step);
            check(
                bytes,
                &StoredCatalog::read(input, bytes.len() as u64, true, |_| true).unwrap(),
            );
        }
    }
}

#[test]
fn a_length_past_the_end_of_the_file_ends_the_reading() {
    let good = store(&[b"before a malformed length"]);
    for len in [6, u32::MAX] {
        let mut bytes = good.clone();
        bytes.extend_from_slice(&len.to_le_bytes());
        bytes.extend_from_slice(b"short");
        let read = StoredCatalog::read(&bytes[..], bytes.len() as u64, true, |_| true).unwrap();
        assert_eq!(read.whole, good.len() as u64);
        check(&bytes, &read);
    }
}

/// Another instance cuts or appends to the file while it is read: only whole
/// records count, and the fingerprint is of the bytes that were read.
#[test]
fn a_store_changed_while_it_is_read_is_not_taken_for_whole() {
    let one = store(&[b"changed store one"]);
    let two = store(&[b"changed store one", b"changed store two"]);

    let cut = &two[..two.len() - 3];
    let read = StoredCatalog::read(cut, two.len() as u64, true, |_| true).unwrap();
    assert_eq!(
        (read.whole, read.fingerprint),
        (one.len() as u64, fingerprint(cut))
    );
    assert_eq!(read.hashes.len(), 1);

    let read = StoredCatalog::read(&two[..], one.len() as u64, true, |_| true).unwrap();
    assert_eq!(
        (read.whole, read.fingerprint),
        (one.len() as u64, fingerprint(&two))
    );
    assert_eq!(read.hashes.len(), 1);
}

#[test]
fn a_read_error_anywhere_is_returned() {
    let mut file = store(&[b"error one", b"error two"]);
    file.extend_from_slice(&u32::MAX.to_le_bytes());
    file.extend_from_slice(b"torn tail");
    for save in [true, false] {
        for at in 0..=file.len() {
            let input = Trickle {
                fail_at: Some(at),
                ..Trickle::new(&file, 3)
            };
            assert!(
                StoredCatalog::read(input, file.len() as u64, save, |_| true).is_err(),
                "at {at}, save={save}"
            );
        }
    }
}

#[test]
fn only_wanted_containers_are_held_and_each_only_until_it_resolves() {
    let (a, b, c) = (
        b"held only if wanted: a",
        b"held only if wanted: b",
        b"held only if wanted: c",
    );
    let file = store(&[a, b, c]);
    let wanted = [short(a), short(c)];
    let read = StoredCatalog::read(&file[..], file.len() as u64, true, |hash| {
        wanted.contains(&hash)
    })
    .unwrap();
    assert_eq!(
        read.hashes.len(),
        3,
        "the save's index has the unwanted one too"
    );
    let mut stored = read.shaders;
    let held = |stored: &ListedShaders| {
        stored
            .0
            .values()
            .map(|(_, bytes, _)| bytes.len())
            .sum::<usize>()
    };
    assert_eq!(held(&stored), a.len() + c.len());
    assert!(stored.resolve("pixel", short(b)).is_none());

    let shader = stored.resolve("pixel", short(a)).unwrap();
    assert_eq!(&*shader.container, a);
    assert_eq!(shader.full_hash, *blake3::hash(a).as_bytes());
    assert_eq!(held(&stored), c.len());
    // Its bytes are gone, the shader is not.
    assert!(Arc::ptr_eq(
        &shader,
        &stored.resolve("pixel", short(a)).unwrap()
    ));
    assert_eq!(&*stored.resolve("pixel", short(c)).unwrap().container, c);
    assert_eq!(held(&stored), 0);
}

#[test]
fn listed_records_resolve_from_a_store_with_more_than_they_name() {
    let dir = TestDir::new();
    let (a, b, extra) = (
        b"listed stream a",
        b"listed stream b",
        b"listed stream extra",
    );
    let mut shaders = store(&[extra, b, a]);
    let shaders_whole = shaders.len() as u64;
    shaders.extend_from_slice(&u32::MAX.to_le_bytes());
    std::fs::write(dir.0.join(SHADERS_FILE), &shaders).unwrap();

    let body = |hashes: &[u64]| {
        let mut body = vec![hashes.len() as u8];
        for hash in hashes {
            body.push(1);
            body.extend_from_slice(&hash.to_le_bytes());
        }
        body.push(0);
        body
    };
    let bodies = [
        body(&[short(a)]),
        body(&[short(b)]),
        body(&[short(b"stored nowhere"), short(a)]),
    ];
    let mut list = Vec::new();
    write_records(&mut list, 0, TAG, bodies.iter().map(Vec::as_slice)).unwrap();
    std::fs::write(dir.0.join(FILE), &list).unwrap();

    let mut handed = Vec::new();
    let read = read_listed(&dir.0, |p| {
        handed.push(p.key().to_owned());
        Arc::new(p)
    })
    .unwrap();
    let expected: Vec<String> = parse(&list).0.iter().map(Listed::key).collect();
    assert_eq!(handed, expected[..2]);
    assert_eq!(read.without_shader, 1);
    assert_eq!(read.keys, expected.into_iter().collect::<HashSet<_>>());
    assert_eq!(
        (read.shaders, read.shaders_whole),
        shader_index(&dir.0.join(SHADERS_FILE)).unwrap()
    );
    assert_eq!(read.shaders_whole, shaders_whole);
    assert_eq!(
        read.fingerprints,
        SeedFingerprints {
            list: fingerprint(&list),
            shaders: fingerprint(&shaders)
        }
    );
}
