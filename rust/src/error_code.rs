//! The closed set of failure codes that may leave the secret path.
//!
//! Errors from vault operations (export and signing) cross the JNI boundary
//! only as one of these codes. Kotlin maps each code to a fixed user message,
//! so no dependency error text or input byte can reach logs or the UI.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ErrorCode {
    /// The decrypted vault payload is malformed.
    Payload,
    /// The signing request failed a review policy check.
    Policy,
    /// The signing request is not the one that was reviewed.
    Digest,
    /// The ZIP-32 account index is invalid.
    Account,
    /// Anything else, including caught panics.
    Internal,
}

impl ErrorCode {
    #[cfg_attr(not(target_os = "android"), allow(dead_code))]
    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            Self::Payload => "E_PAYLOAD",
            Self::Policy => "E_POLICY",
            Self::Digest => "E_DIGEST",
            Self::Account => "E_ACCOUNT",
            Self::Internal => "E_INTERNAL",
        }
    }
}
