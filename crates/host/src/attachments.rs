//! What a `Send` carries, as the harness gets it (Open Design decision AY). A
//! `media` upload is a photo or a video by its extension, unless the `files`
//! list names it, which makes it a file with the name the phone picked it with.

use at_harness::{media, Attached};
use at_proto::{upload_kind, FileInfo, Media, MediaKind, SentFile, FILE_MAX};

use crate::uploads::Uploads;

/// The uploads a Send names, in the order of `media`. A file over `FILE_MAX`,
/// a `files` entry outside `media`, or an upload that is neither a photo, a
/// video nor a file refuses the whole Send.
pub fn attached(uploads: &Uploads, media: &[String], files: &[SentFile]) -> Result<Vec<Attached>, String> {
    if files.iter().any(|file| !media.contains(&file.upload)) {
        return Err("a file is not among the message's uploads".to_owned());
    }
    media
        .iter()
        .map(|name| {
            let (path, bytes) = uploads.resolve(name)?;
            match (files.iter().find(|file| &file.upload == name), upload_kind(name)) {
                (Some(file), _) => {
                    if bytes > FILE_MAX {
                        return Err(format!("{} is too big: files go up to 25 MB", media::file_name(&file.name)));
                    }
                    let info = FileInfo { name: media::file_name(&file.name), bytes };
                    Ok(Attached { path, kind: MediaKind::File, file: Some(info) })
                }
                (None, Some(kind)) => Ok(Attached { path, kind, file: None }),
                (None, None) => Err(format!("{name} is neither a photo, a video nor a file")),
            }
        })
        .collect()
}

/// The text the composer should still hold after Enter. A caption is what
/// the phone typed; a message with videos or files and no caption holds their
/// hint lines, since they ride in the text.
pub fn unsent_text(text: &str, attached: &[Attached]) -> String {
    if !text.trim().is_empty() {
        return text.to_owned();
    }
    attached.iter().filter(|item| item.kind != MediaKind::Photo).map(media::hint).collect::<Vec<_>>().join("\n")
}

/// The media of a sent message, with the ids the uploads are named by.
pub fn sent(media: &[String], attached: &[Attached]) -> Vec<Media> {
    media
        .iter()
        .zip(attached)
        .filter_map(|(name, item)| Some(Media { id: name.split_once('.')?.0.to_owned(), kind: item.kind, file: item.file.clone() }))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const SEED: &[u8] = b"photo";

    fn id(seed: &[u8]) -> String {
        use sha2::{Digest, Sha256};
        Sha256::digest(seed).iter().map(|byte| format!("{byte:02x}")).collect()
    }

    fn scratch_with(name: &str, bytes: &[u8]) -> (Uploads, std::path::PathBuf) {
        let dir = std::env::temp_dir().join(format!("at-attach-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("dir");
        let uploads = Uploads::new(dir.clone());
        std::fs::write(dir.join(name), bytes).expect("upload");
        (uploads, dir)
    }

    fn sent_file(upload: &str, name: &str) -> SentFile {
        SentFile { upload: upload.to_owned(), name: name.to_owned() }
    }

    #[test]
    fn a_file_entry_makes_its_upload_a_file_whatever_its_extension() {
        let name = format!("{}.jpg", id(SEED));
        let (uploads, dir) = scratch_with(&name, b"12345");
        let picked = vec![sent_file(&name, "scan \"2\".jpg")];
        let items = attached(&uploads, std::slice::from_ref(&name), &picked).expect("sent");
        assert_eq!(
            items,
            vec![Attached {
                path: dir.join(&name).to_string_lossy().into_owned(),
                kind: MediaKind::File,
                file: Some(FileInfo { name: "scan _2_.jpg".into(), bytes: 5 }),
            }]
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn an_upload_without_a_file_entry_is_a_photo_or_a_video_by_its_extension() {
        let name = format!("{}.mp4", id(b"clip"));
        let (uploads, dir) = scratch_with(&name, b"v");
        let items = attached(&uploads, std::slice::from_ref(&name), &[]).expect("sent");
        assert_eq!(items.iter().map(|item| item.kind).collect::<Vec<_>>(), vec![MediaKind::Video]);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_file_over_the_limit_refuses_the_send() {
        let name = format!("{}.log", id(b"big"));
        let (uploads, dir) = scratch_with(&name, b"");
        // A sparse file, so the test does not write 25 MB.
        std::fs::OpenOptions::new().write(true).open(dir.join(&name)).expect("open").set_len(FILE_MAX + 1).expect("len");
        let reason = attached(&uploads, std::slice::from_ref(&name), &[sent_file(&name, "big.log")]).expect_err("refused");
        assert_eq!(reason, "big.log is too big: files go up to 25 MB");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_file_entry_outside_the_media_refuses_the_send() {
        let name = format!("{}.log", id(b"stray"));
        let (uploads, dir) = scratch_with(&name, b"x");
        let reason = attached(&uploads, &[], &[sent_file(&name, "a.log")]).expect_err("refused");
        assert!(reason.contains("not among the message's uploads"), "{reason}");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_media_upload_that_is_neither_a_photo_nor_a_file_refuses_the_send() {
        let name = format!("{}.log", id(b"loose"));
        let (uploads, dir) = scratch_with(&name, b"x");
        let reason = attached(&uploads, std::slice::from_ref(&name), &[]).expect_err("refused");
        assert_eq!(reason, format!("{name} is neither a photo, a video nor a file"));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_name_that_was_not_received_refuses_the_send() {
        let name = format!("{}.log", id(b"missing"));
        let dir = std::env::temp_dir().join(format!("at-attach-{}-missing", std::process::id()));
        let uploads = Uploads::new(dir);
        assert_eq!(attached(&uploads, std::slice::from_ref(&name), &[]), Err(format!("{name} was not received")));
    }

    #[test]
    fn a_message_with_only_files_holds_their_hint_lines_after_enter() {
        let log = Attached {
            path: "/u/a.log".into(),
            kind: MediaKind::File,
            file: Some(FileInfo { name: "a.log".into(), bytes: 3 }),
        };
        let photo = Attached { path: "/u/b.jpg".into(), kind: MediaKind::Photo, file: None };
        let video = Attached { path: "/u/c.mp4".into(), kind: MediaKind::Video, file: None };
        assert_eq!(unsent_text("", std::slice::from_ref(&log)), "[File \"a.log\" (3 bytes) attached at: /u/a.log]");
        assert_eq!(unsent_text("", &[photo.clone(), log.clone()]), "[File \"a.log\" (3 bytes) attached at: /u/a.log]");
        assert_eq!(unsent_text("", std::slice::from_ref(&video)), "[Video attached at: /u/c.mp4]");
        assert_eq!(unsent_text(" look ", std::slice::from_ref(&log)), " look ");
        assert_eq!(unsent_text("", std::slice::from_ref(&photo)), "", "a photo is held as its token, not text");
    }

    #[test]
    fn a_sent_file_keeps_its_name_and_size_and_its_id() {
        let name = format!("{}.log", id(b"sent"));
        let item = Attached { path: "/u/x".into(), kind: MediaKind::File, file: Some(FileInfo { name: "a.log".into(), bytes: 3 }) };
        assert_eq!(
            sent(std::slice::from_ref(&name), std::slice::from_ref(&item)),
            vec![Media { id: id(b"sent"), kind: MediaKind::File, file: item.file.clone() }]
        );
    }
}
