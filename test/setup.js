import $ from 'jquery';

// adapterPath() reads the last <script> tag at load time, so provide one
// that looks like the adapter being served from /js/.
document.head.innerHTML = '<script src="http://localhost/js/json_adapter.js"></script>';

window.jQuery = $;
window.$ = $;
