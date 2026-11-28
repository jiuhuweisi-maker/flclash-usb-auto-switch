$ErrorActionPreference = "Stop"

$edge = Get-Process msedge -ErrorAction SilentlyContinue
if ($edge) {
    Write-Host "[Edge] Closing running Microsoft Edge windows..."
    $edge | ForEach-Object { if ($_.MainWindowHandle -ne [IntPtr]::Zero) { $_.CloseMainWindow() | Out-Null } }
    Start-Sleep -Seconds 2
    if (Get-Process msedge -ErrorAction SilentlyContinue) {
        Stop-Process -Name msedge -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
    }
}

$py = @'
import json, os
from pathlib import Path

local = Path(os.environ["LOCALAPPDATA"]) / "Microsoft" / "Edge" / "User Data"
pref = local / "Default" / "Preferences"
ls = local / "Local State"

if pref.exists():
    d = json.loads(pref.read_text(encoding="utf-8", errors="replace"))
    changed = []

    ec = d.get("edge_copilot", {})
    if isinstance(ec, dict) and "msa_eligibility_info" in ec:
        ec.pop("msa_eligibility_info", None)
        changed.append("cleared edge_copilot.msa_eligibility_info")

    ai = d.get("account_info")
    if isinstance(ai, list):
        for item in ai:
            if isinstance(item, dict) and "edge_account_location" in item:
                old = item.pop("edge_account_location", None)
                changed.append(f"cleared account_info.edge_account_location (was {old})")

    if d.get("countryid_at_install") == 17230:
        d["countryid_at_install"] = 19024  # JP
        changed.append("updated countryid_at_install (17230 CN -> 19024 JP)")

    pref.write_text(json.dumps(d, ensure_ascii=False), encoding="utf-8")
    print("Edge Preferences:", ", ".join(changed) if changed else "nothing to clear")

if ls.exists():
    d2 = json.loads(ls.read_text(encoding="utf-8", errors="replace"))
    d2["variations_safe_seed_permanent_consistency_country"] = "JP"
    d2["variations_country"] = "JP"
    ls.write_text(json.dumps(d2, ensure_ascii=False), encoding="utf-8")
    print("Edge Local State: variations_country & safe_seed set to JP.")
'@

$py | python -
Write-Host "[Edge] Done! Please reopen Microsoft Edge to check Copilot Chat."
