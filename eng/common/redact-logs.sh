#!/usr/bin/env bash

# Redacts secrets from all binlogs under the input path, in place.
# If redaction cannot be completed, the binlogs are deleted so that unredacted logs are never uploaded,
# and the script exits with a non-zero exit code.
#
# Usage: redact-logs.sh --input <path> [--binlog-tool-version <version>] [--tokens-file <path>]
#                       [--package-feed <url>] [token ...]

show_usage() {
  echo "Usage: redact-logs.sh --input <path> [options] [token ...]"
  echo "  --input <path>                 Directory containing binlogs to redact (searched recursively)"
  echo "  --binlog-tool-version <value>  Version of the binlogtool package (default: 1.0.11)"
  echo "  --tokens-file <path>           File with additional strings to redact, one per line ('# ' comments ignored)"
  echo "  --package-feed <url>           Feed used to install binlogtool"
}

source="${BASH_SOURCE[0]}"

# resolve $source until the file is no longer a symlink
while [[ -h "$source" ]]; do
  scriptroot="$( cd -P "$( dirname "$source" )" && pwd )"
  source="$(readlink "$source")"
  # if $source was a relative symlink, we need to resolve it relative to the path where the
  # symlink file was located
  [[ $source != /* ]] && source="$scriptroot/$source"
done
scriptroot="$( cd -P "$( dirname "$source" )" && pwd )"

input_path=''
binlog_tool_version='1.0.11'
tokens_file=''
package_feed='https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-public/nuget/v3/index.json'
tokens=()

while (($# > 0)); do
  lowerI="$(echo "$1" | tr "[:upper:]" "[:lower:]")"
  case $lowerI in
    --input|-inputpath)
      input_path=$2
      shift 2
      ;;
    --binlog-tool-version|-binlogtoolversion)
      binlog_tool_version=$2
      shift 2
      ;;
    --tokens-file|-tokensfilepath)
      tokens_file=$2
      shift 2
      ;;
    --package-feed|-packagefeed)
      package_feed=$2
      shift 2
      ;;
    --help|-h)
      show_usage
      exit 0
      ;;
    *)
      tokens+=("$1")
      shift 1
      ;;
  esac
done

if [[ -z "$input_path" ]]; then
  echo "Missing required parameter '--input <path>'" >&2
  show_usage
  exit 1
fi

if [[ ! -d "$input_path" ]] || [[ -z "$(find "$input_path" -type f -name '*.binlog' -print -quit 2>/dev/null)" ]]; then
  echo "No binlogs found under '$input_path'. Nothing to redact."
  exit 0
fi

# Resolve to an absolute path since the tool is run from the tool manifest directory.
input_path="$(cd "$input_path" && pwd)"
if [[ -n "$tokens_file" && -f "$tokens_file" ]]; then
  tokens_file="$(cd "$(dirname "$tokens_file")" && pwd)/$(basename "$tokens_file")"
fi

redaction_succeeded=false

remove_binlogs_on_failure() {
  if [[ "$redaction_succeeded" != true ]]; then
    echo "##vso[task.logissue type=error]There was an error while trying to redact logs. Binlogs under '$input_path' were deleted to avoid publishing unredacted logs."
    find "$input_path" -type f -name '*.binlog' -print -exec rm -f {} + 2>/dev/null
  fi
}

# Also covers helpers in tools.sh that call 'exit' directly.
trap remove_binlogs_on_failure EXIT

# Since this script doesn't necessarily execute in the same step that ran the
# build.ps1/sh script this variable isn't automatically set.
ci=true
disable_configure_toolset_import=1
. "$scriptroot/tools.sh"

InitializeDotNetCli true
dotnet="$_InitializeDotNetCli/dotnet"

package_name='binlogtool'

if "$dotnet" tool list -g | grep -qi "$package_name"; then
  "$dotnet" tool uninstall "$package_name" -g
fi

tool_path="$scriptroot/../../.tools"
mkdir -p "$tool_path"
cd "$tool_path" || exit 1

echo "Installing Binlog redactor CLI..."
if [[ ! -f "$tool_path/dotnet-tools.json" && ! -f "$tool_path/.config/dotnet-tools.json" ]]; then
  "$dotnet" new tool-manifest || exit 1
fi
"$dotnet" tool install "$package_name" --local --source "$package_feed" -v minimal --version "$binlog_tool_version" || exit 1

if [[ -n "$tokens_file" && -f "$tokens_file" ]]; then
  echo "Adding additional sensitive data for redaction from file: $tokens_file"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="$(echo "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ "$line" == "# "* ]] && continue
    tokens+=("$line")
  done < "$tokens_file"
fi

redact_args=()
for token in ${tokens[@]+"${tokens[@]}"}; do
  if [[ "$token" =~ ^\$\(.*\)$ ]]; then
    echo "Ignoring token $token as it is probably unexpanded AzDO variable"
  elif [[ -n "$token" ]]; then
    redact_args+=("-p:$token")
  fi
done

"$dotnet" binlogtool redact --input:"$input_path" --recurse --in-place ${redact_args[@]+"${redact_args[@]}"} || exit 1

redaction_succeeded=true
echo 'done.'
