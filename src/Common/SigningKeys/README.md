# OpenPGP verification keys

SignTool and SignCheck embed the following public keys. They verify packages with a
temporary GnuPG home and a keyring containing only the keys shipped in their assembly.

| Key | Primary fingerprint | Upstream source |
| --- | --- | --- |
| Microsoft release signing | `BC528686B50D79E339D3721CEB3E94ADBE1229CF` | [microsoft.asc](https://packages.microsoft.com/keys/microsoft.asc) |
| Microsoft general signing | `AA86F75E427A19DD33346403EE4D7792F748182B` | [microsoft-2025.asc](https://packages.microsoft.com/keys/microsoft-2025.asc) and [microsoft-rolling.asc](https://packages.microsoft.com/keys/microsoft-rolling.asc) supplied identical bytes when pinned. |
| Azure Linux RPM release signing | `2BC94FFF7015A5F28F1537AD0CD9FED33135CE90` | [Azure Linux 3.0 RPM key](https://github.com/microsoft/azurelinux/blob/aa588bc8b7d82bc0fa8ff23040f6f52d8adea556/SPECS/azurelinux-repos/MICROSOFT-RPM-GPG-KEY) |
| .NET release signing (SignCheck only) | `A30E1CAFB4BBD279FEC7E47CFDBF53C24DB4872E` | [.NET release key 2023](https://dot.net/release-key-2023) |

The [Microsoft Linux package repository documentation](https://learn.microsoft.com/en-us/linux/packages)
publishes the two Microsoft package fingerprints. The [Azure Linux security update guide](https://learn.microsoft.com/en-us/azure/azure-linux/manage-common-vulnerabilities-exposures)
publishes the full Mariner RPM release signing fingerprint. The .NET release
fingerprint above was read from the public key served by the .NET download site.

To reproduce the comparison for the Azure Linux key, run these commands from this
directory with the same GnuPG tools used by the verifier:

```sh
curl -fsSLo azurelinux.asc https://raw.githubusercontent.com/microsoft/azurelinux/aa588bc8b7d82bc0fa8ff23040f6f52d8adea556/SPECS/azurelinux-repos/MICROSOFT-RPM-GPG-KEY
gpg --show-keys --with-fingerprint azurelinux.asc
gpg --dearmor < azurelinux.asc | cmp - MICROSOFT-RPM-GPG-KEY.gpg
```

When a verification fails, identify the package and signer, then confirm any
rotation or renewal with the publisher. Compare the full fingerprint against
independent publisher information. For a confirmed update, download the public
key, inspect it, and convert it to the binary OpenPGP format used by the keyring:

```sh
gpg --show-keys --with-fingerprint candidate.asc
gpg --dearmor --output candidate.gpg candidate.asc
```

Update the applicable embedded resources, this table, and a representative signed
package test in the same PR. Link the upstream confirmation and record which packages
still need the previous key.
