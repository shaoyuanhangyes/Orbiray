use std::{
    env,
    io::{self, Write},
};
use tokio::net::TcpListener;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

#[cfg(unix)]
async fn preview(port: u16) -> Result<(TcpListener, axum::Router)> {
    use argon2::password_hash::rand_core::{OsRng, RngCore};
    use std::{
        fs::{self, DirBuilder, OpenOptions},
        os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
        path::PathBuf,
    };

    let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, port)).await?;
    let home = env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or("local preview requires an absolute HOME")?;
    let dir = home.join("Library/Application Support/Orbiray/Preview");
    DirBuilder::new().recursive(true).mode(0o700).create(&dir)?;
    let meta = dir.symlink_metadata()?;
    if !meta.is_dir() || meta.permissions().mode() & 0o077 != 0 {
        return Err("preview data requires a private directory (0700)".into());
    }
    let key = dir.join("signing.key");
    let mut secret = [0u8; 32];
    match OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&key)
    {
        Ok(mut file) => {
            OsRng
                .try_fill_bytes(&mut secret)
                .map_err(|_| "no OS randomness")?;
            file.write_all(&secret)?;
            file.sync_all()?;
        }
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
            let meta = key.symlink_metadata()?;
            if !meta.is_file() || meta.len() != 32 || meta.permissions().mode() & 0o077 != 0 {
                return Err("invalid or non-private preview signing key".into());
            }
            io::Read::read_exact(&mut fs::File::open(key)?, &mut secret)?;
        }
        Err(e) => return Err(e.into()),
    }
    let app = media_server::preview_app(&dir.join("library.sqlite"), &secret).await?;
    Ok((listener, app))
}

async fn shutdown(local: bool) {
    if local {
        // The Mac app owns the pipe's write end. EOF also covers abnormal parent exits.
        // Avoid a blocking Tokio stdin task that would prevent shutdown on SIGINT.
        let (tx, rx) = tokio::sync::oneshot::channel();
        std::thread::spawn(move || {
            let _ = io::copy(&mut io::stdin().lock(), &mut io::sink());
            let _ = tx.send(());
        });
        tokio::select! {
            _ = rx => (),
            _ = tokio::signal::ctrl_c() => (),
        }
    } else {
        let _ = tokio::signal::ctrl_c().await;
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    let args: Vec<_> = env::args().skip(1).collect();
    let (listener, app) = match args.as_slice() {
        [] => {
            let secret = env::var("ORBIRAY_JWT_SECRET")
                .map_err(|_| "set ORBIRAY_JWT_SECRET to at least 32 random bytes")?;
            let url = env::var("ORBIRAY_DATABASE_URL")
                .unwrap_or_else(|_| "sqlite://orbiray.sqlite".into());
            let app = media_server::app(&url, secret.as_bytes()).await?;
            let addr = env::var("ORBIRAY_BIND").unwrap_or_else(|_| "127.0.0.1:8787".into());
            (TcpListener::bind(addr).await?, app)
        }
        #[cfg(unix)]
        [mode] if mode == "--local-preview" => preview(8787).await?,
        #[cfg(unix)]
        [mode, flag, port] if mode == "--local-preview" && flag == "--port" => {
            preview(port.parse()?).await?
        }
        _ => return Err("unexpected media-server arguments".into()),
    };
    println!("Orbiray listening on {}", listener.local_addr()?);
    io::stdout().flush()?;
    axum::serve(listener, app)
        .with_graceful_shutdown(shutdown(!args.is_empty()))
        .await?;
    Ok(())
}
