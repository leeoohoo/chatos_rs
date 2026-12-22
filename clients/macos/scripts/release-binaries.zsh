# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

# Keep the allowlist independent of the bundle under inspection. Review the
# library names when changing the pinned PostgreSQL runtime.
chatos_release_binaries() {
  local contents="$1/Contents"
  local pg="$contents/Resources/Tools/darwin-arm64/postgresql"
  local bundled_file
  SIGNED_EXECUTABLES=(
    "$contents/MacOS/ChatOSSwift"
    "$contents/MacOS/chatos_local_agent_host"
    "$contents/MacOS/ChatOSMediaWorker"
    "$contents/MacOS/ChatOSCodeReadWorker"
    "$contents/MacOS/ChatOSAgentWorker"
    "$contents/MacOS/chatos_voice_worker"
    "$contents/Frameworks/libonnxruntime.1.24.4.dylib"
    "$contents/Frameworks/libsherpa-onnx-c-api.dylib"
    "$contents/Resources/Tools/darwin-arm64/rg"
    "$contents/Resources/Tools/darwin-arm64/ps"
    "$contents/MacOS/chatos_desktop_postgres"
    "$pg/bin/initdb"
    "$pg/bin/pg_ctl"
    "$pg/bin/postgres"
    "$pg/lib/libcom_err.3.0.dylib"
    "$pg/lib/libcrypto.3.dylib"
    "$pg/lib/libgssapi_krb5.2.2.dylib"
    "$pg/lib/libiconv.2.dylib"
    "$pg/lib/libicudata.77.dylib"
    "$pg/lib/libicui18n.77.1.dylib"
    "$pg/lib/libicuuc.77.1.dylib"
    "$pg/lib/libicuuc.77.dylib"
    "$pg/lib/libk5crypto.3.1.dylib"
    "$pg/lib/libkrb5.3.3.dylib"
    "$pg/lib/libkrb5support.1.1.dylib"
    "$pg/lib/liblz4.1.11.1.dylib"
    "$pg/lib/libpq.5.dylib"
    "$pg/lib/libssl.3.dylib"
    "$pg/lib/libxml2.16.dylib"
    "$pg/lib/libz.1.4.dylib"
    "$pg/lib/libzstd.1.dylib"
    "$pg/lib/postgresql/dict_snowball.dylib"
    "$pg/lib/postgresql/plpgsql.dylib"
    "$pg/lib/postgresql/utf8_and_big5.dylib"
    "$pg/lib/postgresql/utf8_and_cyrillic.dylib"
    "$pg/lib/postgresql/utf8_and_euc2004.dylib"
    "$pg/lib/postgresql/utf8_and_euc_cn.dylib"
    "$pg/lib/postgresql/utf8_and_euc_jp.dylib"
    "$pg/lib/postgresql/utf8_and_euc_kr.dylib"
    "$pg/lib/postgresql/utf8_and_euc_tw.dylib"
    "$pg/lib/postgresql/utf8_and_gb18030.dylib"
    "$pg/lib/postgresql/utf8_and_gbk.dylib"
    "$pg/lib/postgresql/utf8_and_iso8859.dylib"
    "$pg/lib/postgresql/utf8_and_iso8859_1.dylib"
    "$pg/lib/postgresql/utf8_and_johab.dylib"
    "$pg/lib/postgresql/utf8_and_sjis.dylib"
    "$pg/lib/postgresql/utf8_and_sjis2004.dylib"
    "$pg/lib/postgresql/utf8_and_uhc.dylib"
    "$pg/lib/postgresql/utf8_and_win.dylib"
  )
  while IFS= read -r -d '' bundled_file; do
    if (( ${SIGNED_EXECUTABLES[(Ie)$bundled_file]} == 0 )) && [[ $(file -b "$bundled_file") == *Mach-O* ]]; then
      echo "Release App contains an unmanaged Mach-O file: $bundled_file" >&2
      return 1
    fi
  done < <(find "$contents" -type f -print0)
}
