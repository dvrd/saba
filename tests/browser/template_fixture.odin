package saba_ui_test

import assets "shared:saba/assets"
import server "shared:saba/core"
import jsx "shared:saba/jsx"

// The template-test modules are build input of the harness pages: the fixture's
// driver, and the page compiled as a template, which attaches through the
// same framework modules as the rest of the bundle.
template_modules :: proc(allocator := context.allocator) -> []assets.Embedded_File {
	source :: #load("../fixtures/ui_template/page.jsx", string)
	page, err := jsx.compile_page_template(source, "page.jsx", allocator)
	assert(page.supported && err.message == "")
	files := make([]assets.Embedded_File, 2, allocator)
	files[0] = {"driver.js", #load("../fixtures/ui_template/driver.js")}
	files[1] = {"page.js", transmute([]u8)page.javascript}
	return files
}

// The generated HTML is fetched as data, so the browser test can retain DOM
// references before attaching and inject a corrupt second target.
template_response :: proc(request: ^server.Request) -> server.Response {
	if request.path != "/template-test/fragment" {
		return {status = .Not_Found}
	}
	source :: #load("../fixtures/ui_template/page.jsx", string)
	page, err := jsx.compile_page_template(source, "page.jsx", request.allocator)
	if !page.supported || err.message != "" {
		return {status = .Internal_Server_Error}
	}
	return server.make_response(request, .OK, {{"Content-Type", "text/html; charset=utf-8"}}, transmute([]u8)page.html)
}
