mod auth;
mod relay;
mod tunnel;

use std::{
    io::{self, Read},
    net::SocketAddr,
    path::PathBuf,
};

use anyhow::Result;
use clap::{Parser, Subcommand};

#[derive(Parser)]
#[command(name = "kiln-net", about = "Encrypted tunnel and relay helper for kiln")]
struct Cli {
    #[command(subcommand)]
    cmd: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Make an Ed25519 key once in FILE (mode 0600) and print its public half.
    Key { file: PathBuf },
    /// Sign stdin with the Ed25519 key in FILE and print the hex signature.
    Sign { file: PathBuf },
    /// Run the relay HTTP server and reverse proxy non-relay requests to --server.
    Relay {
        #[arg(long)]
        listen: SocketAddr,
        #[arg(long)]
        server: String,
        #[arg(long)]
        udp_port: Option<u16>,
        #[arg(long)]
        folder: Option<PathBuf>,
    },
    /// Accept authenticated tunnels for a worker and forward streams to --target.
    Serve {
        #[arg(long)]
        relay: String,
        #[arg(long)]
        team: String,
        #[arg(long)]
        folder: PathBuf,
        #[arg(long)]
        name: String,
        #[arg(long)]
        target: SocketAddr,
    },
    /// Connect to workers read from stdin and open a local loopback port for each.
    Connect {
        #[arg(long)]
        relay: String,
        #[arg(long)]
        team: String,
        #[arg(long)]
        folder: PathBuf,
        #[arg(long)]
        name: String,
    },
}

#[tokio::main]
async fn main() {
    if let Err(err) = run().await {
        eprintln!("kiln-net: {err}");
        std::process::exit(1);
    }
}

async fn run() -> Result<()> {
    match Cli::parse().cmd {
        Command::Key { file } => {
            let key = auth::ensure_key_file(&file)?;
            println!("{}", key.public());
            Ok(())
        }
        Command::Sign { file } => {
            let key = auth::read_key_file(&file)?;
            let mut input = Vec::new();
            io::stdin().read_to_end(&mut input)?;
            let sig = key.sign(&input);
            println!("{}", auth::encode_signature(&sig));
            Ok(())
        }
        Command::Relay {
            listen,
            server,
            udp_port,
            folder,
        } => relay::run_relay(listen, server, udp_port, folder).await,
        Command::Serve {
            relay,
            team,
            folder,
            name,
            target,
        } => tunnel::run_serve(relay, team, folder, name, target).await,
        Command::Connect {
            relay,
            team,
            folder,
            name,
        } => tunnel::run_connect(relay, team, folder, name).await,
    }
}
