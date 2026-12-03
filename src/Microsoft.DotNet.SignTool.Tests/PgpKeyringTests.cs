// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using Microsoft.Build.Utilities;
using Microsoft.DotNet.Build.Tasks.Installers;
using Microsoft.SignCheck.Logging;
using Microsoft.SignCheck.Verification;
using Xunit;

namespace Microsoft.DotNet.SignTool.Tests;

// GNUPGHOME is process-wide. Run these tests separately from other GnuPG users.
[CollectionDefinition(nameof(PgpKeyringTests), DisableParallelization = true)]
public class PgpKeyringTestCollection { }

[Collection(nameof(PgpKeyringTests))]
public class PgpKeyringTests : IDisposable
{
    private readonly DirectoryInfo _temp = Directory.CreateTempSubdirectory();
    private readonly string _previousHome = Environment.GetEnvironmentVariable("GNUPGHOME");
    private readonly string _home;

    public PgpKeyringTests()
    {
        _home = _temp.CreateSubdirectory("caller").FullName;
        Environment.SetEnvironmentVariable("GNUPGHOME", _home);
        File.WriteAllText(Path.Combine(_home, "gpg.conf"), "no-default-keyring\nkeyring caller.gpg\n");
        File.Copy(Resource("CallerKeyring.gpg"), Path.Combine(_home, "caller.gpg"));
    }

    public void Dispose()
    {
        Environment.SetEnvironmentVariable("GNUPGHOME", _previousHome);
        _temp.Delete(recursive: true);
    }

    public static bool CanVerifyPgp
    {
        get
        {
            if (OperatingSystem.IsWindows())
                return false;
            try
            {
                return Process.Run("gpg", ["--version"]).ExitCode == 0;
            }
            catch (Win32Exception)
            {
                return false;
            }
        }
    }

    [ConditionalFact(typeof(PgpKeyringTests), nameof(CanVerifyPgp))]
    public void VerificationUsesOnlyBundledKeys()
    {
        string package = Resource("CallerSigned.deb");
        VerifyWithCallerKeyring(package);
        string[] before = SnapshotCallerHome();

        var taskLog = new TaskLoggingHelper(new FakeBuildEngine(), "SignTool");
        Assert.Equal(SigningStatus.NotSigned, VerifySignatures.IsSignedDeb(taskLog, package));
        Assert.Equal(before, SnapshotCallerHome());

        Log log = new(Path.Combine(_temp.FullName, "signcheck.log"), Path.Combine(_temp.FullName, "error.log"),
            Path.Combine(_temp.FullName, "results.xml"), LogVerbosity.Normal, consoleOutput: false);
        try
        {
            var verifier = new DebVerifier(log, new Exclusions(), SignatureVerificationOptions.None);
            string trustedPackage = Resource("SignedDeb.deb");
            Assert.True(verifier.VerifySignature(trustedPackage, parent: null, virtualPath: trustedPackage).IsSigned);
            Assert.False(verifier.VerifySignature(package, parent: null, virtualPath: package).IsSigned);
        }
        finally
        {
            log.Close();
        }
        Assert.Equal(before, SnapshotCallerHome());
    }

    [ConditionalFact(typeof(PgpKeyringTests), nameof(CanVerifyPgp))]
    public void ExplicitImportHonorsCallerConfiguration()
    {
        Microsoft.SignCheck.Utils.DownloadAndConfigurePublicKeys(_temp.FullName);
        Assert.Equal(0, Process.Run("gpg", ["--list-keys", "BC528686B50D79E339D3721CEB3E94ADBE1229CF"]).ExitCode);
    }

    // CallerSigned.deb is the SignedDeb.deb fixture with its _gpgorigin replaced by
    // a detached signature from the test-only public key in CallerKeyring.gpg.
    private void VerifyWithCallerKeyring(string package)
    {
        string signature = Path.Combine(_temp.FullName, "signature");
        string contents = Path.Combine(_temp.FullName, "contents");
        using (var archive = new ArReader(File.OpenRead(package), leaveOpen: false))
        using (var combined = File.Create(contents))
        {
            while (archive.GetNextEntry() is ArEntry entry)
            {
                if (entry.Name.TrimEnd('/') == "_gpgorigin")
                {
                    using var output = File.Create(signature);
                    entry.DataStream.CopyTo(output);
                }
                else
                {
                    entry.DataStream.CopyTo(combined);
                }
            }
        }
        Assert.Equal(0, Process.Run("gpg", ["--verify", signature, contents]).ExitCode);
    }

    private string[] SnapshotCallerHome() =>
        Directory.GetFiles(_home, "*", SearchOption.AllDirectories).Order()
            .Select(path => $"{path} {Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(path)))}").ToArray();

    private static string Resource(string name) => Path.Combine(AppContext.BaseDirectory, "Resources", name);
}
