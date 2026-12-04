# JNI_OnLoad finds this class by name and binds its natives with RegisterNatives,
# so neither the class nor its native methods may be renamed or removed.
-keep class org.zcash.airgap.airgapped_zcash_signer.NativeSigner { native <methods>; }
