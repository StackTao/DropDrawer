//! Partials: where an unfinished download lives and who it belongs to.

use super::*;

pub(crate) struct PartialLease<'a> {
    paths: &'a DashSet<PathBuf>,
    path: &'a Path,
}

impl<'a> PartialLease<'a> {
    pub(crate) fn acquire(paths: &'a DashSet<PathBuf>, path: &'a Path) -> Option<Self> {
        paths.insert(path.to_owned()).then(|| Self { paths, path })
    }
}

impl Drop for PartialLease<'_> {
    fn drop(&mut self) {
        self.paths.remove(self.path);
    }
}

pub(crate) fn part_path_for(dest_path: &Path) -> PathBuf {
    let mut os = OsString::from(dest_path.as_os_str());
    os.push(".dropdrawer.part");
    PathBuf::from(os)
}

/// Only resume inside a directory we created for this item and destination.
pub(crate) fn partial_directory(dest: &Path, item: &str) -> anyhow::Result<PathBuf> {
    use std::io::Write;
    let parent = dest.parent().unwrap_or(Path::new("."));
    std::fs::create_dir_all(parent)?;
    let name = dest
        .file_name()
        .ok_or_else(|| anyhow::anyhow!("missing destination filename"))?;
    let mut hash = blake3::Hasher::new();
    hash.update(name.as_encoded_bytes())
        .update(&[0])
        .update(item.as_bytes());
    let label = format!(".dropdrawer-transfer-{}", hash.finalize().to_hex());
    let marker = format!("DropDrawer partial v1\n{label}");
    let mut builder = std::fs::DirBuilder::new();
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    for index in 0u32.. {
        let dir = parent.join(if index == 0 {
            label.clone()
        } else {
            format!("{label}-{index}")
        });
        let owner = dir.join("owner");
        match builder.create(&dir) {
            Ok(()) => {
                std::fs::File::create_new(&owner)?.write_all(marker.as_bytes())?;
                return Ok(dir);
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                if std::fs::symlink_metadata(&dir).is_ok_and(|m| m.is_dir())
                    && std::fs::symlink_metadata(&owner)
                        .is_ok_and(|m| m.is_file() && m.len() == marker.len() as u64)
                    && std::fs::read(&owner).is_ok_and(|bytes| bytes == marker.as_bytes())
                {
                    return Ok(dir);
                }
            }
            Err(e) => return Err(e.into()),
        }
    }
    anyhow::bail!("no available partial directory")
}

/// Records which drawer item a `.dropdrawer.part` file belongs to.
pub(crate) fn part_owner_path_for(part_path: &Path) -> PathBuf {
    let mut os = OsString::from(part_path.as_os_str());
    os.push(".owner");
    PathBuf::from(os)
}

/// Partials written before owners were recorded have no owner file; keep resuming
/// those as before. Otherwise the partial must belong to `item_id`.
pub(crate) async fn partial_belongs_to(owner_path: &Path, item_id: &str) -> bool {
    match tokio::fs::symlink_metadata(owner_path).await {
        Ok(meta) if meta.is_file() && meta.len() <= item_id.len() as u64 + 2 => {
            tokio::fs::read_to_string(owner_path)
                .await
                .is_ok_and(|owner| owner.trim() == item_id)
        }
        Ok(_) => false,
        Err(e) => e.kind() == std::io::ErrorKind::NotFound,
    }
}
