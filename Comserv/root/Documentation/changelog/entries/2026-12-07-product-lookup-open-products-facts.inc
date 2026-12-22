<div id="2026-12-07-product-lookup-open-products-facts" class="cl-entry">
<h3>2026-12-07 — Product lookup checks Open Products Facts after a food miss</h3>
<p class="doc-body"><strong>What.</strong> A barcode the food catalog does not have is now checked in Open Products Facts before the web-title search. A hit fills the same fields (name, brand, size, ingredients, description, image). Stored rows are not rewritten.</p>
<p class="doc-body"><strong>Why.</strong> Open Food Facts only covers food. Filament and other non-food barcodes need the sibling catalog, which uses the same API and no key. An Amazon-style code is still not a catalog barcode, so that scan stays a manual entry.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/ProductLookup.pm</code>, <code>t/product_lookup.t</code></p>
</div>
