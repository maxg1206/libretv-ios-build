import Foundation

/// 注入到页面的同步桥。
///
/// WKWebView 的 `addScriptMessageHandler` 是异步的，而网页侧在模块初始化时就要
/// 同步拿到 `isNative()` / `getConfig()`，因此改用 `prompt()` +
/// `WKUIDelegate.runJavaScriptTextInputPanelWithPrompt` 把返回值同步带回去。
/// 这个方法不会弹任何 UI——代理方法里直接 `completionHandler` 返回字符串即可。
enum Bridge {

    static let prefix = "__libretv__"

    static let script: String = {
        """
        (function () {
          if (window.LibreTVNative) return;
          function call(method, payload) {
            try {
              var res = window.prompt('\(prefix)' + JSON.stringify({ m: method, a: payload === undefined ? null : payload }));
              return res == null ? '' : String(res);
            } catch (e) {
              return '';
            }
          }
          window.LibreTVNative = {
            chunkSize: 131072,
            isNative: function () { return call('isNative') === '1'; },
            getBaseUrl: function () { return call('getBaseUrl'); },
            getConfig: function () { return call('getConfig'); },
            openPlayer: function (url, title) { call('openPlayer', [url, title || '']); },
            openBrowser: function (url) { call('openBrowser', url); },
            toast: function (msg) { call('toast', msg); },
            requestStoragePermission: function () { call('requestStoragePermission'); },
            getStorageState: function () { return call('getStorageState'); },
            exitApp: function () { call('exitApp'); },
            setScreenBrightness: function (value) { call('setScreenBrightness', value); },
            getScreenBrightness: function () { return call('getScreenBrightness'); },
            resetScreenBrightness: function () { call('resetScreenBrightness'); },
            setKeepScreenOn: function (on) { call('setKeepScreenOn', on ? 1 : 0); },
            beginFileSave: function (name) { return call('beginFileSave', name); },
            appendFileChunk: function (token, base64) { return call('appendFileChunk', [token, base64]) === '1'; },
            endFileSave: function (token) { return call('endFileSave', token); }
          };
        })();
        """
    }()
}
