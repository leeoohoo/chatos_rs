// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chatos_desktop_postgres::DatabaseLease;
use std::io::{self, IsTerminal, Write};

fn main() -> io::Result<()> {
    if io::stdout().is_terminal() || !std::env::args().skip(1).eq(["--lease-stdio"]) {
        return Err(io::Error::other(
            "expected --lease-stdio over private pipes",
        ));
    }
    let lease = DatabaseLease::acquire()?;
    writeln!(io::stdout(), "{}", lease.url()?)?;
    io::stdout().flush()?;
    io::copy(&mut io::stdin(), &mut io::sink())?;
    Ok(())
}
