extends Node
## Minimal CrazyGames SDK v3 bridge for web builds. The portal checks for the SDK, so the
## game reports loading and gameplay phases. Every call is a no-op off the web, when the SDK
## script is missing, or when the SDK never finishes initialising (local test runs).

var enabled := false


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	if not OS.has_feature("web"):
		return
	# Install a queue in the page so calls made before SDK.init() resolves are not lost.
	_js("""
(function () {
  if (window.__cgQueue) return 'ready';
  window.__cgQueue = [];
  window.__cgReady = false;
  var api = window.CrazyGames && window.CrazyGames.SDK;
  if (!api) return 'missing';
  window.__cgCall = function (name) {
    if (window.__cgReady) {
      try { api.game[name](); } catch (e) {}
    } else {
      window.__cgQueue.push(name);
    }
  };
  api.init().then(function () {
    window.__cgReady = true;
    var pending = window.__cgQueue || [];
    window.__cgQueue = [];
    for (var i = 0; i < pending.length; i++) {
      try { api.game[pending[i]](); } catch (e) {}
    }
  }).catch(function () { window.__cgQueue = []; });
  return 'ok';
})()
""")
	enabled = true


func loading_stop() -> void:
	_call("loadingStop")


func gameplay_start() -> void:
	_call("gameplayStart")


func gameplay_stop() -> void:
	_call("gameplayStop")


func happytime() -> void:
	_call("happytime")


func _call(name: String) -> void:
	if not enabled:
		return
	_js("if (window.__cgCall) window.__cgCall('%s');" % name)


func _js(code: String) -> Variant:
	if not OS.has_feature("web"):
		return null
	# The bridge only exists in web builds, so reach it by name to keep desktop builds parsing.
	var js: Variant = Engine.get_singleton("JavaScriptBridge")
	if js == null:
		return null
	return js.call("eval", code, true)
