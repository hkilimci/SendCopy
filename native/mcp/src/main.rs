//! Lets AI agents send with the SendCopy app of this computer, over MCP. The app starts nothing here: the agent runs this program, and it asks the app.
mod app;
mod server;
mod tools;

use std::{io::{stdin, IsTerminal}, process::ExitCode};

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    if std::env::args().nth(1).as_deref() == Some("--version") {
        println!("sendcopy-mcp {}", env!("CARGO_PKG_VERSION"));
        return ExitCode::SUCCESS;
    }
    if stdin().is_terminal() {
        eprintln!("An AI agent runs this program. Open Settings in SendCopy to connect one.");
        return ExitCode::FAILURE;
    }
    let result = match app::App::find() {
        Ok(app) => server::serve(tools::Tools::new(app)).await,
        Err(error) => Err(error),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => { eprintln!("{error}"); ExitCode::FAILURE }
    }
}
