# Result publishing

Read this only after every planned page exists and passes visual verification.

Use design_scout_publish_project_files once for the final result set:

    {
      "title": "Product website",
      "summary": "Twelve independent SVG pages.",
      "outputKind": "svg",
      "expectedPageCount": 12,
      "sourceIds": ["builtin:land-book"],
      "pages": [
        {
          "key": "home",
          "title": "Home",
          "path": "design/home.svg",
          "format": "svg",
          "pageGroup": "home",
          "viewport": "desktop"
        }
      ]
    }

Rules:

- Include every PagePlan entry and no verification artifacts.
- expectedPageCount equals pages.length and the generated count.
- Paths are project-relative; never pass project IDs, workspace IDs, absolute paths, data paths, scope IDs, or session IDs.
- The Host injects the authoritative scope and workspace root.
- SVG output accepts only SVG pages; static-site output accepts only HTML pages.
- The plugin reads files directly, validates boundaries and formats, computes hashes, and returns metadata plus PublishReceipt without echoing page bodies.

After publishing:

1. Require receipt.acceptedPageCount to equal expectedPageCount.
2. Call design_scout_list_results and verify the complete page manifest.
3. Call design_scout_read_result_page for at least one exact page.
4. Tell the user the result is in the plugin's 设计结果 tab; AI access is through list/read tools.

Do not ask the user for a result-library URL, preview URL, localhost address, or file URL. The resultAccess object returned by the tools is authoritative. Visual verification uses the project files before publishing, not a copied settings-page address.

If any step fails, keep project files and report the exact incomplete stage. Do not claim the result is visible in the plugin.
