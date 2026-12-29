require("setupkoenv")

G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):wrap({
    anti_alias_ui = true,
    color_rendering = false,
    language = "en",
})

local CatalogService = require("apps/bokopds/catalog_service")
local lfs = require("libs/libkoreader-lfs")

-- These are native service paths reached by USB insertion and suspend. They
-- must remain loadable even though the full file manager and reader are not
-- shipped in the BokOPDS runtime.
assert(require("ui/elements/mass_storage"), "USB mass-storage service did not load")
require("document/canvascontext"):init(require("device"))
local usb_confirmation = require("ui/widget/confirmbox"):new{
    text = "Share storage via USB?",
    ok_text = "Share",
}
assert(usb_confirmation:getSize().w > 0,
    "USB confirmation dialog dependency chain did not render")
usb_confirmation:free()
local shell_stub = {}
package.loaded["apps/reader/readerui"] = { instance = nil }
package.loaded["apps/filemanager/filemanager"] = { instance = shell_stub }
G_reader_settings:saveSetting("screensaver_type", "disable")
G_reader_settings:makeFalse("screensaver_show_message")
local Screensaver = require("ui/screensaver")
Screensaver:setup()
assert(Screensaver.ui == shell_stub and Screensaver:getMode() == "disable",
    "minimal suspend service did not bind to the BokOPDS shell")
Screensaver:show()
Screensaver:close()

local base_url = assert(os.getenv("BOKOPDS_TEST_BASE_URL"))
local download_dir = assert(os.getenv("BOKOPDS_TEST_DOWNLOAD_DIR"))
local tls_base_url = assert(os.getenv("BOKOPDS_TLS_BASE_URL"))
local tls_wrong_url = assert(os.getenv("BOKOPDS_TLS_WRONG_URL"))
local tls_unknown_url = assert(os.getenv("BOKOPDS_TLS_UNKNOWN_URL"))
local auth_base_url = assert(os.getenv("BOKOPDS_AUTH_BASE_URL"))
local mime = require("mime")

local SecureHttp = require("apps/bokopds/secure_http")
local wildcard = { extensions = function()
    return { subjectAltName = { dNSName = { "*.example.org" } } }
end }
assert(SecureHttp.certificateMatchesHost(wildcard, "books.example.org"))
assert(not SecureHttp.certificateMatchesHost(wildcard, "example.org"))
assert(not SecureHttp.certificateMatchesHost(wildcard, "a.books.example.org"))

local tls_response = CatalogService.fetchTask(tls_base_url .. "/root.xml", "", "")()
assert(tls_response.ok, "trusted TLS catalog failed: " .. tostring(tls_response.error))
local wrong_host = CatalogService.fetchTask(tls_wrong_url .. "/root.xml", "", "")()
assert(not wrong_host.ok and tostring(wrong_host.error):find("does not match", 1, true),
    "wrong-host TLS certificate was accepted")
local unknown_ca = CatalogService.fetchTask(tls_unknown_url .. "/root.xml", "", "")()
assert(not unknown_ca.ok, "unknown TLS certificate authority was accepted")

local cross_origin = CatalogService.fetchTask(auth_base_url .. "/auth-check",
    "secret-user", "secret-password", base_url)()
assert(cross_origin.ok and cross_origin.body == "none",
    "catalog credentials leaked to a cross-origin URL")
local same_origin = CatalogService.fetchTask(auth_base_url .. "/auth-check",
    "user%25", "password%2Fvalue", auth_base_url)()
assert(same_origin.ok and same_origin.body ==
    "Basic " .. mime.b64("user%25:password%2Fvalue"),
    "catalog credentials were changed before same-origin Basic authentication")

-- Exercise the complete Basic-auth catalog flow, not only header construction.
local auth_missing = CatalogService.fetchTask(
    auth_base_url .. "/protected.xml", "", "", auth_base_url)()
assert(not auth_missing.ok and auth_missing.code == 401,
    "protected catalog accepted a request without credentials")
local auth_rejected = CatalogService.fetchTask(auth_base_url .. "/protected.xml",
    "catalog-user", "wrong-password", auth_base_url)()
assert(not auth_rejected.ok and auth_rejected.code == 403,
    "protected catalog accepted incorrect credentials")
local auth_catalog = CatalogService.fetchTask(auth_base_url .. "/protected.xml",
    "catalog-user", "catalog-password", auth_base_url)()
assert(auth_catalog.ok, "valid catalog credentials were rejected")
local protected_feed, protected_parse_error = CatalogService.parse(
    auth_catalog.body, auth_base_url .. "/protected.xml")
assert(protected_feed and #protected_feed.entries == 2, protected_parse_error)
local protected_download = CatalogService.downloadTask({
    href = auth_base_url .. "/protected-book.epub",
    type = "application/epub+zip",
    book_author = "Authenticated Author",
    book_title = "Authenticated Book",
}, download_dir, "catalog-user", "catalog-password", auth_base_url)()
assert(protected_download.ok and
    lfs.attributes(protected_download.path, "mode") == "file",
    "authenticated acquisition download failed")
local rejected_download = CatalogService.downloadTask({
    href = auth_base_url .. "/protected-book.epub",
    type = "application/epub+zip",
    book_author = "Rejected Author",
    book_title = "Rejected Book",
}, download_dir, "catalog-user", "wrong-password", auth_base_url)()
assert(not rejected_download.ok and
    not lfs.attributes(download_dir .. "/Rejected Author - Rejected Book.epub", "mode") and
    not lfs.attributes(download_dir .. "/Rejected Author - Rejected Book.epub.bokopds.part", "mode"),
    "failed authenticated download left a book or partial file")
local redirected = CatalogService.fetchTask(base_url .. "/redirect",
    "secret-user", "secret-password", base_url)()
assert(redirected.ok and redirected.final_url == auth_base_url .. "/auth-check")
assert(redirected.body == "none", "catalog credentials leaked across a redirect")

local denied_remote_http = SecureHttp.validateUrl("http://example.com/catalog")
assert(not denied_remote_http, "plain remote HTTP was accepted")

do
    local http = require("socket.http")
    local original, requests = http.request, {}
    local redirect
    http.request = function(request)
        table.insert(requests, request)
        if #requests == 1 then return 1, 302, { location = redirect } end
        request.sink('{"tag_name":"v0.0.0","assets":[]}')
        return 1, 200, {}
    end
    local Update = require("bokopds_update")
    for _, url in ipairs({"https://example.invalid/other", "https://github.com:444/other",
            "http://127.0.0.1/other", "https://github.com@other.invalid/file"}) do
        redirect, requests = url, {}
        assert(Update.check().error and #requests == 1, "update followed " .. url)
    end
    redirect, requests = "https://release-assets.githubusercontent.com/file", {}
    local result = Update.check()
    http.request = original
    assert(result.message and #requests == 2 and requests[2].url == redirect)
    for _, request in ipairs(requests) do assert(not request.headers.Authorization) end
end

local unrelated_partial = assert(io.open(download_dir .. "/another-application.part", "w"))
unrelated_partial:write("keep")
unrelated_partial:close()
local owned_partial = assert(io.open(download_dir .. "/old.bokopds.part", "w"))
owned_partial:write("remove")
owned_partial:close()
CatalogService.cleanupPartFiles(download_dir)
assert(lfs.attributes(download_dir .. "/another-application.part", "mode") == "file",
    "cleanup removed an unrelated partial file")
assert(not lfs.attributes(download_dir .. "/old.bokopds.part", "mode"),
    "cleanup did not remove a BokOPDS-owned partial file")

local response = CatalogService.fetchTask(base_url .. "/root.xml", "", "")()
assert(response.ok, "catalog fetch failed: " .. tostring(response.status or response.code))
local feed, parse_error = CatalogService.parse(response.body, base_url .. "/root.xml")
assert(feed, parse_error)
assert(feed.title == "Test Library", "wrong feed title")
assert(#feed.entries == 2, "wrong feed entry count")
assert(feed.entries[1].title == "Newest books" and not feed.entries[1].publication,
    "navigation entry was not parsed")
assert(feed.entries[2].title == "A Test Book" and feed.entries[2].publication,
    "publication entry was not parsed")
assert(feed.entries[2].author == "Alex Author", "author was not parsed")
assert(#feed.entries[2].acquisitions == 2, "acquisitions were not parsed")
assert(feed.search_url == base_url .. "/opds/search?q=%s", "search template was not parsed")
assert(feed.next_url == base_url .. "/opds/page/2", "pagination link was not parsed")

local sorted_catalog, sorted_catalog_error = CatalogService.parse([[
<feed xmlns="http://www.w3.org/2005/Atom">
  <title>Sorted catalog navigation</title>
  <entry><title>Popular books</title>
    <link rel="http://opds-spec.org/sort/popular" href="/popular.atom"
          type="application/atom+xml;profile=opds-catalog;kind=acquisition"/>
  </entry>
  <entry><title>New books</title>
    <link rel="http://opds-spec.org/sort/new" href="/new.atom"
          type="application/atom+xml;profile=opds-catalog;kind=acquisition"/>
  </entry>
</feed>]], base_url .. "/sorted.xml")
assert(sorted_catalog, sorted_catalog_error)
assert(sorted_catalog.entries[1].url == base_url .. "/popular.atom" and
    sorted_catalog.entries[2].url == base_url .. "/new.atom",
    "OPDS sort navigation relations were not parsed as catalog links")

local empty_content_feed, empty_content_error = CatalogService.parse([[
<feed xmlns="http://www.w3.org/2005/Atom"
      xmlns:dcterms="http://purl.org/dc/terms/">
  <title>Empty content fallback</title>
  <entry><title>La Metamorfosis</title><content type="text"></content>
    <summary>Fallback summary</summary><dcterms:language>es</dcterms:language>
    <link rel="http://opds-spec.org/acquisition" href="/book.epub"
          type="application/epub+zip"/>
  </entry>
</feed>]], base_url .. "/empty-content.xml")
assert(empty_content_feed, empty_content_error)
assert(empty_content_feed.entries[1].summary == "Fallback summary" and
    empty_content_feed.entries[1].language == "es",
    "empty Atom content did not fall back to summary or dcterms language")

local metadata_feed, metadata_error = CatalogService.parse([[
<feed xmlns="http://www.w3.org/2005/Atom"
      xmlns:dc="http://purl.org/dc/terms/"
      xmlns:os="http://a9.com/-/spec/opensearch/1.1/">
  <title>Known total</title>
  <os:totalResults>63</os:totalResults>
  <os:startIndex>0</os:startIndex>
  <os:itemsPerPage>20</os:itemsPerPage>
  <link rel="next" href="?pageNumber=1"/>
  <entry><title>French book</title><dc:language>fr-CA</dc:language>
    <link rel="http://opds-spec.org/acquisition" href="/fr.epub" type="application/epub+zip"/>
  </entry>
</feed>]], base_url .. "/known.xml")
assert(metadata_feed, metadata_error)
assert(metadata_feed.total_items == 63 and metadata_feed.items_per_page == 20 and
    metadata_feed.current_remote_page == 1, "OpenSearch paging metadata was not parsed")
assert(metadata_feed.entries[1].language == "fr-ca",
    "OPDS 1 publication language was not normalized")

local json_metadata, json_metadata_error = CatalogService.parse([[
{
  "metadata": {"title":"Known JSON total","numberOfItems":21,"itemsPerPage":10,"currentPage":1},
  "publications": [{
    "metadata": {"title":"Ukrainian book","language":["uk"]},
    "links": [{"rel":"download","href":"/uk.epub","type":"application/epub+zip"}]
  }]
}
]], base_url .. "/known.json")
assert(json_metadata, json_metadata_error)
assert(json_metadata.total_items == 21 and json_metadata.entries[1].language == "uk",
    "OPDS 2 paging or language metadata was not parsed")

local json_navigation, json_navigation_error = CatalogService.parse([[
{
  "metadata": {"title":"OPDS 2 navigation"},
  "links": [{
    "rel":["search"],
    "href":"/all{?query,per-page,page}",
    "type":"application/opds+json",
    "templated":true
  }],
  "navigation": [{
    "title":"Newest books",
    "href":"/new-releases",
    "rel":["http://opds-spec.org/sort/new"],
    "type":"application/opds+json"
  }]
}
]], base_url .. "/opds2/root.json")
assert(json_navigation, json_navigation_error)
assert(json_navigation.entries[1].url == base_url .. "/new-releases",
    "direct OPDS 2 navigation URL was not parsed")
assert(json_navigation.search_url == base_url .. "/all?query=%s",
    "OPDS 2 query URI template was not normalized for search: " ..
        tostring(json_navigation.search_url))

for _, invalid_json in ipairs({
    [[{"metadata":1}]],
    [[{"links":[{"rel":"search"}]}]],
    [[{"publications":[1]}]],
    [[{"publications":[{"metadata":1}]}]],
}) do
    local invalid_feed, invalid_error = CatalogService.parse(invalid_json,
        base_url .. "/invalid.json")
    assert(not invalid_feed and invalid_error == "Catalog JSON has an invalid OPDS structure",
        "schema-invalid OPDS JSON did not return a controlled parse error")
end

local hierarchy_feed, hierarchy_error = CatalogService.parse([[
<feed xmlns="http://www.w3.org/2005/Atom">
  <title>Deep catalog page</title>
  <link rel="up" href="../authors" type="application/atom+xml;profile=opds-catalog"/>
  <link rel="start" href="/opds/root" type="application/atom+xml;profile=opds-catalog"/>
</feed>]], base_url .. "/opds/authors/clarke")
assert(hierarchy_feed, hierarchy_error)
assert(hierarchy_feed.up_url == base_url .. "/opds/authors",
    "catalog parent link was not resolved")
assert(hierarchy_feed.start_url == base_url .. "/opds/root",
    "catalog start link was not resolved")

local related_parent, related_parent_error = CatalogService.parse([[
<feed xmlns="http://www.w3.org/2005/Atom">
  <title>Books alphabetically</title>
  <entry>
    <title>Book one</title>
    <link rel="related" href="/opds/author/42" type="application/atom+xml"
          title="Books by Ada Author"/>
    <link rel="related" href="/opds/series/1" type="application/atom+xml"
          title="Series one"/>
  </entry>
  <entry>
    <title>Book two</title>
    <link rel="related" href="/opds/author/42" type="application/atom+xml"
          title="Books by Ada Author"/>
    <link rel="related" href="/opds/series/2" type="application/atom+xml"
          title="Series two"/>
  </entry>
</feed>]], base_url .. "/opds/author/42/alphabet")
assert(related_parent, related_parent_error)
assert(related_parent.up_url == base_url .. "/opds/author/42",
    "common related catalog link was not inferred as the parent")
assert(related_parent.up_title == "Books by Ada Author",
    "inferred catalog parent title was not retained")

local json_hierarchy, json_hierarchy_error = CatalogService.parse([[
{
  "metadata": { "title": "JSON deep page" },
  "links": [
    { "rel": ["up"], "href": "../authors" },
    { "rel": ["start"], "href": "/opds/root" }
  ]
}
]], base_url .. "/opds/authors/clarke")
assert(json_hierarchy, json_hierarchy_error)
assert(json_hierarchy.up_url == base_url .. "/opds/authors",
    "JSON catalog parent link was not resolved")
assert(json_hierarchy.start_url == base_url .. "/opds/root",
    "JSON catalog start link was not resolved")

local descriptor_response = CatalogService.fetchTask(
    base_url .. "/search-description.xml", "", "")()
assert(descriptor_response.ok, "OpenSearch description fetch failed")
local search_template, search_error = CatalogService.parseSearchDescription(
    descriptor_response.body, base_url .. "/search-description.xml")
assert(search_template, search_error)
assert(search_template == base_url .. "/opds/catalog?q=%s",
    "OpenSearch template was not resolved")

local descriptor_feed, descriptor_feed_error = CatalogService.parse([[
<feed xmlns="http://www.w3.org/2005/Atom">
  <title>Descriptor Search</title>
  <link rel="search" href="/search-description.xml"
        type="application/opensearchdescription+xml"/>
</feed>]], base_url .. "/descriptor-root.xml")
assert(descriptor_feed, descriptor_feed_error)
assert(descriptor_feed.search_descriptor_url == base_url .. "/search-description.xml",
    "OpenSearch descriptor link was not detected")
assert(not descriptor_feed.search_url, "descriptor URL was mistaken for a search template")

local cover_path = download_dir .. "/cover.jpg"
do
    local path = download_dir .. "/external.jpg"
    local function load(url, approval)
        return CatalogService.coverTask(url, path, "catalog-user", "catalog-password",
            base_url, approval)()
    end
    local direct = load(auth_base_url .. "/covers/1.jpg?private=1")
    assert(not direct.ok and direct.approval.origin == auth_base_url and
        direct.approval.redirects == 0 and not lfs.attributes(path),
        "external cover did not pause for approval or exposed the query")
    local url = base_url .. "/redirect-cover"
    local pending = load(url)
    assert(not pending.ok and pending.approval.origin == auth_base_url and
        pending.approval.redirects == 1 and not lfs.attributes(path) and
        not lfs.attributes(path .. CatalogService.COVER_PART_SUFFIX),
        "redirected cover bypassed approval or left a partial file")
    assert(load(url, pending.approval).ok, "approved cover failed or leaked credentials")
end
local cover = CatalogService.coverTask(feed.entries[2].image, cover_path, "", "", base_url)()
assert(cover.ok and lfs.attributes(cover_path, "mode") == "file", "cover was not cached")
local cover_width, cover_height = CatalogService.coverDimensions(cover_path)
assert(cover_width == 64 and cover_height == 64,
    "cover dimensions were not read before aspect-fit decoding")
local oversized_cover_path = download_dir .. "/oversized.png"
local oversized_cover = CatalogService.coverTask(base_url .. "/covers/oversized.png",
    oversized_cover_path, "", "", base_url)()
assert(not oversized_cover.ok and
    oversized_cover.error == "cover image dimensions are too large" and
    not lfs.attributes(oversized_cover_path, "mode"),
    "oversized cover image was accepted")
local invalid_cover_path = download_dir .. "/invalid.jpg"
local invalid_cover = CatalogService.coverTask(base_url .. "/covers/not-an-image.jpg",
    invalid_cover_path, "", "", base_url)()
assert(not invalid_cover.ok and
    invalid_cover.error == "cover file is not a supported image" and
    not lfs.attributes(invalid_cover_path, "mode") and
    not lfs.attributes(invalid_cover_path .. CatalogService.COVER_PART_SUFFIX, "mode"),
    "non-image cover or its partial file was retained")

local acquisition = feed.entries[2].acquisitions[1]
assert(acquisition.book_title == "A Test Book" and acquisition.book_author == "Alex Author",
    "publication metadata was not attached to the acquisition")
assert(CatalogService.suggestedFilename(acquisition) == "Alex Author - A Test Book.epub",
    "author and title were not used for the download filename")
local download = CatalogService.downloadTask(acquisition, download_dir, "", "")()
assert(download.ok, "download failed: " .. tostring(download.error))
assert(lfs.attributes(download.path, "mode") == "file", "downloaded file does not exist")
assert(download.path:match("Alex Author %- A Test Book%.epub$"),
    "downloaded file did not use author and title: " .. tostring(download.path))
local file = assert(io.open(download.path, "rb"))
local contents = file:read("*a")
file:close()
local original = assert(io.open("../../tests/fixtures/books/sample.epub", "rb"))
assert(contents == original:read("*a"), "direct download changed the EPUB")
original:close()

do
    local util = require("util")
    local disk_usage, open = util.diskUsage, io.open
    local plan = CatalogService.planDownload(acquisition, download_dir)
    local function checkFailure(expected)
        local result = CatalogService.downloadTask(plan, download_dir, "", "")()
        assert(not result.ok and result.error:find(expected, 1, true) and
            not lfs.attributes(plan.partial_path) and not lfs.attributes(plan.destination_path),
            "failed download was published or left a partial file: " .. tostring(result.error))
    end
    io.open = function(path, mode)
        local handle = open(path, mode)
        if path ~= plan.partial_path then return handle end
        return {
            write = function(_, chunk) return handle:write(chunk) end,
            close = function()
                assert(handle:close())
                return nil, "final write failed"
            end,
        }
    end
    checkFailure("final write failed")
    io.open = open
    plan.href = base_url .. "/empty.epub"
    checkFailure("empty")
    plan.href = acquisition.href
    plan.length = 1 -- An incorrect catalog length must not bypass the streamed limit.
    local available = 64 * 1024 * 1024
    util.diskUsage = function() return { available = available } end
    checkFailure("free space")
    available = available + #contents - 1
    checkFailure("too large")
    for _ = 1, 2 do
        available = available + 1
        assert(CatalogService.downloadTask(plan, download_dir, "", "")().ok)
        assert(os.remove(plan.destination_path))
    end
    util.diskUsage = disk_usage

    plan = CatalogService.planDownload({ href = base_url .. "/book.txt", type = "text/plain" }, download_dir)
    local http = require("socket.http")
    local original_request = http.request
    for _, media in ipairs({ "Text/HTML; charset=UTF-8", "application/xhtml+xml" }) do
        http.request = function(request)
            assert(request.sink("<html><body>Please sign in</body></html>"))
            return 1, 200, { ["content-type"] = media }
        end
        checkFailure("HTML")
    end
    http.request = original_request
    plan.href = base_url .. "/auth-check"
    assert(CatalogService.downloadTask(plan, download_dir, "", "")().ok)
    assert(os.remove(plan.destination_path))
end

local second_download = CatalogService.downloadTask(acquisition, download_dir, "", "")()
assert(second_download.ok and second_download.path:match("Alex Author %- A Test Book%-2%.epub$"),
    "an existing filename was overwritten instead of receiving a collision suffix")
assert(lfs.attributes(download.path, "mode") == "file" and
    lfs.attributes(second_download.path, "mode") == "file",
    "collision-safe downloads did not preserve both files")

local unicode_name = CatalogService.suggestedFilename({
    href = base_url .. "/books/epub",
    type = "application/epub+zip",
    book_author = "Саган Франсуаза",
    book_title = "Здравствуй, грусть",
})
assert(unicode_name == "Саган Франсуаза - Здравствуй, грусть.epub",
    "Unicode author and title were not preserved")
local long_name = CatalogService.suggestedFilename({
    href = base_url .. "/books/epub",
    type = "application/epub+zip",
    book_author = "Author/With:Invalid*Characters?",
    book_title = string.rep("Very long title ", 30),
})
assert(#long_name <= 180 and long_name:match("%.epub$") and
    not long_name:find("[/\\:*?\"<>|]"),
    "long or filesystem-unsafe filename was not safely shortened")

-- Run the shell synchronously so the tests control redirect and cancellation timing.
local Trapper = require("ui/trapper")
local original_run = Trapper.dismissableRunInSubprocess
local shell = require("apps/bokopds/shell"):new{
    settings = require("luasettings"):wrap({}),
    network_manager = { isConnected = function() return true end },
}
local catalog = { id = "redirect", url = base_url .. "/opds", download_directory = download_dir }
do
    local Update = require("bokopds_update")
    local check, confirm, download = Update.check, Trapper.confirm, Update.download
    local checks, downloads = 0, 0
    Trapper.dismissableRunInSubprocess = function(_, task) return true, task() end
    Trapper.confirm = function() return false end
    Update.check = function() checks = checks + 1; return { version = "99.0.0" } end
    Update.download = function() downloads = downloads + 1 end
    shell:checkAppUpdate(true)
    assert(checks == 0, "automatic checks must be opt-in")
    shell:activate("preferences")
    shell:activate("app-updates")
    shell:activate("toggle-update-check")
    shell:checkAppUpdate(true)
    shell:checkAppUpdate(true)
    assert(checks == 1 and shell.update_result.version == "99.0.0")
    shell:activate("check-updates")
    shell:activate("install-update")
    assert(checks == 2 and downloads == 0, "cancelled update started downloading")
    shell:back()
    assert(shell.screen == "preferences")
    shell:back()
    local clock = os.time
    os.time = function() return 200000 end
    for _, age in ipairs({86399, 86400, 86401, -1}) do
        shell.settings:saveSetting("last_update_check", os.time() - age)
        local before = checks
        shell:checkAppUpdate(true)
        assert(checks == before + (age == 86399 and 0 or 1))
    end
    os.time = clock
    shell:clearStatus()
    Update.check = function() return { manual = true } end
    shell.settings:saveSetting("last_update_check", "bad timestamp")
    shell:checkAppUpdate(true)
    assert(shell.status and shell.status:find("Update available") and not shell.update_result.version)
    shell:clearStatus()
    Update.check, Trapper.confirm, Update.download = check, confirm, download
end
Trapper.dismissableRunInSubprocess = function()
    return true, { ok = false, error = "could not resolve host" }
end
shell:loadFeed(catalog.url, catalog)
assert(shell.screen == "catalogs" and shell.network_connected and shell.status:find("DNS"),
    "one failed hostname lookup marked the reader offline")
shell:clearStatus()
Trapper.dismissableRunInSubprocess = function()
    return true, { ok = true, final_url = catalog.url .. "/",
        body = [[{"navigation":[{"title":"Books","href":"books","type":"application/opds+json"}]}]] }
end
shell:loadFeed(catalog.url, catalog)
assert(shell.current_feed.entries[1].url == catalog.url .. "/books")
assert(shell.current_feed.source_url == catalog.url)
shell:goHome()
Trapper.dismissableRunInSubprocess = function() error("cache miss") end
shell:loadFeed(catalog.url, catalog)
assert(shell.current_feed.entries[1].url == catalog.url .. "/books", "cached redirect lost its base")
shell.current_feed.search_descriptor_url = base_url .. "/search"
shell.showSearch = function() end
Trapper.dismissableRunInSubprocess = function()
    return true, { ok = true, final_url = base_url .. "/api/search.xml",
        body = [[<OpenSearchDescription><Url type="application/atom+xml" template="find?q={searchTerms}"/></OpenSearchDescription>]] }
end
shell:prepareSearch()
assert(shell.current_feed.search_url == base_url .. "/api/find?q=%s", "wrong search base")

-- Advance the clock inside a single pending request, without restarting its worker.
local UIManager = require("ui/uimanager")
local time = require("ui/time")
local schedule, tick = UIManager.scheduleIn
UIManager.scheduleIn = function(_, delay, fn)
    assert(delay == 1)
    tick = fn
end
local expired = false
Trapper.dismissableRunInSubprocess = function(_, _, widget)
    local wait = widget.catalog_wait
    widget.dismiss_callback = function() expired = true end
    local function advance(seconds)
        wait.started = time.now() - time.s(seconds)
        tick()
    end
    advance(14)
    assert(not wait.asking and wait.elapsed == 14)
    advance(15)
    assert(wait.asking and wait.deadline == 30)
    shell:activate("wait-more")
    assert(not expired and not wait.asking and wait.ask_at == 45)
    advance(44)
    assert(not wait.asking)
    advance(45)
    assert(wait.asking)
    advance(59)
    assert(not expired)
    advance(60)
    assert(expired)
    return false
end
local finished, timeout = shell:requestCatalog(catalog.url, catalog, "Opening catalog")
UIManager.scheduleIn = schedule
assert(finished and not timeout.ok and not shell.catalog_wait and not shell.dismiss_callback)
assert(shell:catalogFailureMessage(timeout) == shell:catalogFailureMessage({ code = "wantread" }))
tick()
assert(not shell.busy)

local workers = 0
Trapper.dismissableRunInSubprocess = function(_, task)
    workers = workers + 1
    assert(task().ok)
    return false -- Cancel arrived after the book was renamed.
end
local item = { acquisition = { href = base_url .. "/books/sample.epub", type = "application/epub+zip" } }
local queue = {
    { key = "first", value = item }, { key = "second", value = item },
}
local done, failed, cancelled, keys, files = shell:runDownloadQueue(queue, catalog)
assert(cancelled and workers == 1 and done == 1 and failed == 0 and keys[1] == "first")
assert(lfs.attributes(files[1].path, "size") > 0)

-- A conversion that finishes just before cancellation still counts, but the queue stops.
workers = 0
done, failed, cancelled, keys, files = shell:runDownloadQueue(queue, catalog, true)
assert(cancelled and workers == 1 and done == 1 and failed == 0 and keys[1] == "first")
assert(files[1].converted_kepub and files[1].path:match("%.kepub%.epub$"))

local pending = CatalogService.planDownload(item.acquisition, download_dir, { convert_to_kepub = true })
Trapper.dismissableRunInSubprocess = function()
    assert(shell.busy_detail:find("KEPUB") and shell.active_progress_path)
    assert(io.open(pending.partial_path, "wb")):close()
    assert(io.open(pending.convert_partial_path, "wb")):close()
    return false
end
done, failed, cancelled = shell:runDownloadQueue(queue, catalog, true)
Trapper.dismissableRunInSubprocess = original_run
assert(cancelled and done == 0 and failed == 0 and not shell.active_progress_path and not shell.busy_detail)
assert(not lfs.attributes(pending.partial_path) and not lfs.attributes(pending.convert_partial_path))

-- KEPUB format recognition, conversion, and progress reporting
local KepubConverter = require("apps/bokopds/kepub_converter")
local Archiver = require("ffi/archiver")

assert(CatalogService.isKepub({ href = base_url .. "/books/test.kepub.epub", type = "application/epub+zip" }),
    "isKepub did not detect .kepub.epub extension")
assert(CatalogService.isKepub({ href = base_url .. "/books/test.epub", type = "application/x-kobo-epub+zip" }),
    "isKepub did not detect Kobo EPUB media type")
assert(CatalogService.formatName({ href = base_url .. "/books/test.kepub.epub", type = "application/epub+zip" }) == "KEPUB",
    "formatName did not return KEPUB for .kepub.epub")
assert(CatalogService.formatName({ href = base_url .. "/books/test.epub", type = "application/epub+zip" }) == "EPUB",
    "formatName did not return EPUB for standard EPUB")
assert(CatalogService.isConvertibleEpub({ href = base_url .. "/books/test.epub", type = "application/epub+zip" }),
    "standard EPUB should be convertible")
assert(not CatalogService.isConvertibleEpub({ href = base_url .. "/books/test.kepub.epub", type = "application/x-kobo-epub+zip" }),
    "native KEPUB should not be marked convertible")
assert(not CatalogService.isConvertibleEpub({ href = base_url .. "/books/test.pdf", type = "application/pdf" }),
    "PDF should not be marked convertible")
assert(CatalogService.suggestedFilename({
    href = base_url .. "/books/test.epub",
    type = "application/epub+zip",
    book_author = "Alex Author",
    book_title = "Converted Book",
    convert_to_kepub = true,
}) == "Alex Author - Converted Book.kepub.epub",
    "converted EPUB filename did not use .kepub.epub extension")
assert(CatalogService.suggestedFilename({
    href = base_url .. "/books/Native%20Book.kepub.epub",
    type = "application/x-kobo-epub+zip",
}) == "Native Book.kepub.epub",
    "native KEPUB URL filename duplicated extension")
local pdf_plan = CatalogService.planDownload({
    href = base_url .. "/books/test.pdf",
    type = "application/pdf",
    book_title = "Manual",
}, download_dir, { convert_to_kepub = true })
assert(pdf_plan.convert_to_kepub == false and pdf_plan.destination_path:match("%.pdf$"),
    "planDownload applied KEPUB conversion to a PDF")

-- transformXhtml tests
local raw_xhtml = [[<?xml version="1.0" encoding="UTF-8"?>
<html><head><title>Test</title></head>
<body>
<h1>Title</h1>
<p>First sentence. Second sentence! &amp; third &mdash; Café… «Bonjour!»</p>
<p>Break<br/>and<i/>and<a id="x"/>end.</p>
<p><img src="c.png" alt="Cover"/></p>
<pre><code>keep raw. code.</code></pre>
<svg><rect width="1" height="1"/></svg>
<ul><li>Item one.</li></ul>
<table><tr><td>Cell.</td></tr></table>
</body></html>]]
local transformed = KepubConverter.transformXhtml(raw_xhtml)
assert(transformed:find('class="kobostylehacks"', 1, true), "missing kobostylehacks style")
assert(transformed:find('<div id="book-columns"><div id="book-inner">', 1, true), "missing Kobo body wrappers")
assert(transformed:find('</div></div></body>', 1, true), "missing closing Kobo body wrappers")
assert(transformed:find('<span class="koboSpan" id="kobo%.[0-9]+%.1">First sentence%.</span>'),
    "missing sentence 1 koboSpan")
assert(transformed:find('<span class="koboSpan" id="kobo%.[0-9]+%.2">Second sentence!</span>'),
    "missing sentence 2 koboSpan")
assert(transformed:find('<span class="koboSpan" id="kobo%.[0-9]+%.3">&amp; third &mdash; Café…</span>'),
    "entities or UTF-8 ellipsis span mismatch")
assert(transformed:find('<span class="koboSpan" id="kobo%.[0-9]+%.4">«Bonjour!»</span>'),
    "UTF-8 guillemet sentence span mismatch")
assert(transformed:find('<br/>', 1, true), "void tag <br/> was expanded")
assert(transformed:find('<i></i>', 1, true), "self-closing <i> was not expanded")
assert(transformed:find('<a id="x"></a>', 1, true), "self-closing <a> was not expanded")
assert(transformed:find('<span class="koboSpan" id="kobo%.[0-9]+%.1"><img src="c%.png" alt="Cover"/></span>'),
    "img was not wrapped in koboSpan")
assert(transformed:find('<pre><code>keep raw. code.</code></pre>', 1, true),
    "pre/code subtree should not receive koboSpan")
assert(transformed:find('<svg><rect width="1" height="1"/></svg>', 1, true),
    "svg self-closing element should stay untouched")
assert(not transformed:find('<ul>%s*<span'), "span injected directly inside <ul>")
assert(not transformed:find('<table>%s*<span'), "span injected directly inside <table>")
assert(not transformed:find('<tr>%s*<span'), "span injected directly inside <tr>")
assert(KepubConverter.transformXhtml(transformed) == transformed,
    "transformXhtml is not idempotent")

-- transformOpf tests
local opf_v2 = [[<package><metadata><meta content="img-cov" name="cover"/></metadata><manifest><item id="img-cov" href="cover.jpg" media-type="image/jpeg"/></manifest></package>]]
local opf_out = KepubConverter.transformOpf(opf_v2)
assert(opf_out:find('properties="cover-image"', 1, true),
    "transformOpf did not add cover-image property (reversed meta attrs)")
assert(KepubConverter.transformOpf(opf_out) == opf_out,
    "transformOpf is not idempotent")

local opf_existing_props = [[<package><metadata><meta name="cover" content="c1"/></metadata><manifest><item id="c1" href="c.jpg" media-type="image/jpeg" properties="foo"/></manifest></package>]]
local opf_existing_out = KepubConverter.transformOpf(opf_existing_props)
assert(opf_existing_out:find('properties="foo cover-image"', 1, true),
    "transformOpf did not append cover-image to existing properties")

-- The first server requires credentials. The sample.epub server rejects them.
local sample_progress_path = download_dir .. "/sample.progress"
local sample_acq = CatalogService.planDownload({
    href = base_url .. "/redirect-book.epub",
    type = "application/epub+zip",
    book_author = "Sample Author",
    book_title = "Sample Book",
    length = 2040,
}, download_dir, { convert_to_kepub = true })
local sample_dl = CatalogService.downloadTask(sample_acq, download_dir,
    "catalog-user", "catalog-password", base_url, sample_progress_path)()
assert(sample_dl.ok and sample_dl.converted_kepub == true,
    "sample.epub KEPUB download/conversion failed: " .. tostring(sample_dl.error))
assert(sample_dl.path:match("Sample Author %- Sample Book%.kepub%.epub$"),
    "converted file did not receive .kepub.epub name: " .. tostring(sample_dl.path))
assert(not lfs.attributes(sample_acq.partial_path, "mode") and
    not lfs.attributes(sample_acq.convert_partial_path, "mode"),
    "leftover .bokopds.part files after conversion")
local last_progress = CatalogService.readProgress(sample_progress_path)
assert(last_progress and last_progress.phase == "finalizing" and last_progress.percent == 100,
    "progress file did not record finalizing 100%")
CatalogService.removeProgress(sample_progress_path)
assert(not lfs.attributes(sample_progress_path, "mode"), "removeProgress did not delete file")

-- Verify converted KEPUB ZIP structure: entry #1 is uncompressed mimetype
local raw_zip = assert(io.open(sample_dl.path, "rb"))
local zip_header = raw_zip:read(128)
raw_zip:close()
local b1, b2, b3, b4 = zip_header:byte(1, 4)
assert(b1 == 0x50 and b2 == 0x4b and b3 == 0x03 and b4 == 0x04,
    "converted KEPUB does not start with ZIP local header")
local method_lo, method_hi = zip_header:byte(9, 10)
assert(method_lo == 0 and method_hi == 0,
    "first ZIP entry (mimetype) is not stored uncompressed")
local fn_lo, fn_hi = zip_header:byte(27, 28)
local fn_len = fn_lo + fn_hi * 256
assert(zip_header:sub(31, 30 + fn_len) == "mimetype",
    "first ZIP entry is not named mimetype")

local verify_reader = Archiver.Reader:new()
assert(verify_reader:open(sample_dl.path), "could not open converted KEPUB")
local found_ch1, found_opf, found_css = false, false, false
for entry in verify_reader:iterate() do
    local data = tonumber(entry.size) == 0 and "" or verify_reader:extractToMemory(entry.path)
    if entry.path == "OEBPS/ch1.xhtml" then
        found_ch1 = true
        assert(data:find('id="book-columns"', 1, true) and
            data:find('class="koboSpan"', 1, true) and
            data:find('class="kobostylehacks"', 1, true),
            "ch1.xhtml in KEPUB was not transformed")
    elseif entry.path == "OEBPS/content.opf" then
        found_opf = true
        assert(data:find('properties="cover-image"', 1, true),
            "content.opf in KEPUB did not receive cover-image property")
    elseif entry.path == "OEBPS/style.css" then
        found_css = true
        assert(data == "body { font-family: serif; }\np { margin: 0.5em 0; }\n",
            "non-XHTML CSS file was modified during conversion")
    end
end
verify_reader:close()
assert(found_ch1 and found_opf and found_css, "converted KEPUB missed expected entries")

-- Verify monotonic progress callbacks directly on convertFile
local sample_copy_in = download_dir .. "/direct-in.epub"
local sample_copy_out = download_dir .. "/direct-out.kepub.epub"
local src_f = assert(io.open(sample_dl.path, "rb"))
local src_bytes = src_f:read("*a")
src_f:close()
local dst_f = assert(io.open(sample_copy_in, "wb"))
dst_f:write(src_bytes)
dst_f:close()
local progress_events = {}
local conv_res = KepubConverter.convertFile(sample_copy_in, sample_copy_out, function(info)
    table.insert(progress_events, info)
end)
assert(conv_res.ok and conv_res.chapters == 2, "direct convertFile failed")
do
    local size = assert(lfs.attributes(sample_copy_out, "size"))
    local limited = download_dir .. "/limited.kepub.epub"
    for _, budget in ipairs({ 1, size - 1, size, size + 1 }) do
        local result = KepubConverter.convertFile(sample_copy_in, limited, nil, budget)
        assert(result.ok == (budget >= size), "wrong KEPUB disk budget boundary")
        if result.ok then assert(os.remove(limited)) end
        assert(not lfs.attributes(limited), "partial KEPUB left after storage failure")
    end
end
assert(#progress_events >= 3 and progress_events[1].percent == 0 and
    progress_events[#progress_events].percent == 100,
    "convertFile progress events did not span 0..100")
for i = 2, #progress_events do
    assert(progress_events[i].percent >= progress_events[i - 1].percent,
        "convertFile progress percent moved backwards")
end

-- Non-ZIP EPUB (1.epub fixture) must fail cleanly without leaving output/part files
local bad_acq = CatalogService.planDownload({
    href = base_url .. "/books/1.epub",
    type = "application/epub+zip",
    book_author = "Bad",
    book_title = "Fixture",
}, download_dir, { convert_to_kepub = true })
local bad_dl = CatalogService.downloadTask(bad_acq, download_dir, "", "", base_url)()
assert(not bad_dl.ok and tostring(bad_dl.error):find("KEPUB conversion failed", 1, true),
    "non-ZIP EPUB should fail KEPUB conversion cleanly")
assert(not lfs.attributes(bad_acq.destination_path, "mode") and
    not lfs.attributes(bad_acq.partial_path, "mode") and
    not lfs.attributes(bad_acq.convert_partial_path, "mode"),
    "failed KEPUB conversion left output or partial files")

-- Path-traversal archive must be rejected cleanly
local unsafe_zip = download_dir .. "/unsafe.epub"
local unsafe_out = download_dir .. "/unsafe.kepub.epub"
local uw = Archiver.Writer:new()
assert(uw:open(unsafe_zip, "zip"))
assert(uw:addFileFromMemory("../evil.xhtml", "<html/>"))
uw:close()
local unsafe_res = KepubConverter.convertFile(unsafe_zip, unsafe_out)
assert(not unsafe_res.ok and tostring(unsafe_res.error):find("unsafe path", 1, true) and
    not lfs.attributes(unsafe_out, "mode"),
    "convertFile accepted a path-traversal archive")

do
    local unsupported = { href = base_url .. "/books/book.unknown", title = "EPUB" }
    assert(not CatalogService.suggestedFilename(unsupported))
    assert(not CatalogService.planDownload(unsupported, download_dir))
    assert(not shell:preferredAcquisition({ acquisitions = { unsupported } }))
    assert(not CatalogService.formatName({ href = base_url .. "/book.epub", type = "application/unknown" }))
    assert(CatalogService.formatName({ href = base_url .. "/book.PDF?download", type = "application/octet-stream" }) == "PDF")
    assert(CatalogService.formatName({ href = base_url .. "/file", type = "application/epub+zip; charset=utf-8" }) == "EPUB")
    local native = { href = base_url .. "/books/sample.epub", type = "application/x-kobo-epub+zip" }
    local good = CatalogService.downloadTask(native, download_dir, "", "")()
    assert(good.ok and good.path:match("%.kepub%.epub$") and not good.converted_kepub)

    -- Untrusted responses must never reach the library, including in a mixed queue.
    local refreshes, original_refresh = 0, shell.markLibraryRefresh
    shell.markLibraryRefresh = function() refreshes = refreshes + 1; return true end
    Trapper.dismissableRunInSubprocess = function(_, task) return true, task() end
    local mixed = { { key = "unknown", value = { acquisition = unsupported } } }
    local invalid = {}
    for i, media in ipairs({ "application/epub+zip", "application/x-kobo-epub+zip", "application/pdf" }) do
        local bad = { href = base_url .. "/books/1.epub", type = media, book_title = "Invalid " .. i }
        invalid[i] = CatalogService.planDownload(bad, download_dir)
        mixed[#mixed + 1] = { key = "invalid" .. i, value = { acquisition = bad } }
    end
    mixed[#mixed + 1] = { key = "valid", value = { acquisition = native } }
    local saved, rejected, stopped = shell:runDownloadQueue(mixed, catalog)
    assert(saved == 1 and rejected == 4 and not stopped and refreshes == 1)
    for _, plan in ipairs(invalid) do
        assert(not lfs.attributes(plan.destination_path) and not lfs.attributes(plan.partial_path))
    end
    shell.markLibraryRefresh = original_refresh
    Trapper.dismissableRunInSubprocess = original_run
end

do
    local validation = require("apps/bokopds/book_validation")
    local path = download_dir .. "/format-check.part"
    local function check(extension, data, expected)
        if type(data) == "table" then
            local writer = Archiver.Writer:new()
            assert(writer:open(path, "zip"))
            for name, body in pairs(data) do assert(writer:addFileFromMemory(name, body)) end
            writer:close()
        else
            local handle = assert(io.open(path, "wb"))
            assert(handle:write(data))
            assert(handle:close())
        end
        local result = validation.validateFile(path, extension, lfs.attributes(path, "size"))
        assert(result.ok == expected, extension .. ": " .. tostring(result.error))
        os.remove(path)
    end
    local html = "<html><body>Book</body></html>"
    local fb2 = "<FictionBook><body><section><p>Book</p></section></body></FictionBook>"
    check(".html", html, true)
    check(".html", "<html><body><script/></body></html>", false)
    check(".fb2", fb2, true)
    check(".fb2", html, false)
    check(".txt", "Hello\nWorld", true)
    check(".txt", "Binary\0data", false)
    check(".fb2.zip", { ["book.fb2"] = fb2 }, true)
    check(".html.zip", { ["book.html"] = html }, true)
    check(".txt.zip", { ["book.txt"] = "Book" }, true)
    check(".fb2.zip", { ["book.fb2"] = html }, false)
    check(".txt.zip", { ["a.txt"] = "one", ["b.txt"] = "two" }, false)
    check(".pdf", "%PDF-1.4\nxref\n0 1\n0000000000 65535 f \ntrailer\n<< /Size 1 >>\nstartxref\n9\n%%EOF\n", true)
    check(".pdf", "%PDF-1.4\ntruncated", false)
    local header = string.rep("\0", 60) .. "BOOKMOBI" .. string.rep("\0", 9) .. "\1\0\0\0\86"
    check(".mobi", header .. string.rep("\0", 20) .. "MOBI\0\0\0\8", true)
    check(".mobi", header, false)
end

print("reader-shell-service-test: ok")
