// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

using System;
using System.Diagnostics;
using System.IO;
using System.Linq;

namespace Microsoft.DotNet.Signing;

internal static class PgpKeyring
{
    internal static string CreateHome(string tempDir)
    {
        if (OperatingSystem.IsWindows())
        {
            throw new PlatformNotSupportedException("PGP package verification requires Linux or macOS.");
        }

        string home = Path.Combine(tempDir, Path.GetRandomFileName());
        Directory.CreateDirectory(home, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        WriteTo(home);
        return home;
    }

    internal static string WriteTo(string directory)
    {
        string path = Path.Combine(directory, "signing-keys.gpg");
        var assembly = typeof(PgpKeyring).Assembly;
        using var keyring = File.Create(path);
        foreach (string resource in assembly.GetManifestResourceNames().Where(name => name.StartsWith("SigningKeys.", StringComparison.Ordinal)))
        {
            using Stream key = assembly.GetManifestResourceStream(resource);
            key.CopyTo(keyring);
        }
        return path;
    }

    internal static (int ExitCode, string Output, string Error) Run(string home, params string[] arguments)
    {
        var startInfo = new ProcessStartInfo("gpg")
        {
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };
        startInfo.ArgumentList.Add("--batch");
        if (home != null)
        {
            startInfo.ArgumentList.Add("--no-options");
            startInfo.ArgumentList.Add("--homedir");
            startInfo.ArgumentList.Add(home);
            startInfo.ArgumentList.Add("--no-auto-key-retrieve");
            startInfo.ArgumentList.Add("--no-default-keyring");
            startInfo.ArgumentList.Add("--keyring");
            startInfo.ArgumentList.Add(Path.Combine(home, "signing-keys.gpg"));
        }
        foreach (string argument in arguments)
        {
            startInfo.ArgumentList.Add(argument);
        }

        using var process = Process.Start(startInfo);
        var error = process.StandardError.ReadToEndAsync();
        string output = process.StandardOutput.ReadToEnd();
        process.WaitForExit();
        return (process.ExitCode, output, error.GetAwaiter().GetResult());
    }
}
