//! Prints new values for the Worker secrets that accounts depend on, in `.env` format:
//!
//! ```sh
//! cargo run --manifest-path server/Cargo.toml --example new-secrets
//! ```
//!
//! Replacing the values a live Worker uses locks everyone out. See the README.

use rolltop_server::secrets::Secrets;

fn main() {
    for (name, value) in Secrets::generate().to_text() {
        println!("{name}={value}");
    }
}
