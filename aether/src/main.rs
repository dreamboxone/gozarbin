// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (C) 2025-2026 CluvexStudio contributors

#![recursion_limit = "256"]

use std::process::ExitCode;
use std::time::Duration;

fn main() -> ExitCode {
    let runtime = match tokio::runtime::Runtime::new() {
        Ok(runtime) => runtime,
        Err(error) => {
            eprintln!("Error: {error}");
            return ExitCode::FAILURE;
        }
    };
    let result = runtime.block_on(aether::run());
    runtime.shutdown_timeout(Duration::from_secs(5));
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("Error: {}", error.detail());
            ExitCode::FAILURE
        }
    }
}
