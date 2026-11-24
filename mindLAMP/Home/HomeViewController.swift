//
//  HomeViewController.swift
//  mindLAMP Consortium
//
//  Created by ZCo Engg Dept on 16/01/20.
//

import UIKit
import WebKit
import LAMP
//import Combine

/// Logs dashboard web views in for the current native session. Bearer users get
/// a fresh single-use token on every open, retried a few times on a weak
/// connection. Basic users are unchanged.
enum DashboardLogin {
    private static var apiBase: URL { URL(string: LampURL.baseURLString)! }
    // Login link: 3 tries of up to 8 s each (TokenManager), 1 s then 3 s apart
    private static let retryDelaysNs: [UInt64] = [1_000_000_000, 3_000_000_000]

    @discardableResult
    static func upgradeIfNeeded() async -> Bool {
        guard User.shared.isLogin() else { return false }
        return await TokenManager.shared.upgradeBasicToBearerIfNeeded(baseURL: apiBase)
    }

    /// Nil if the login link still can't be fetched, so the caller offers a
    /// retry instead of opening the dashboard logged out
    static func url(for url: URL) async -> URL? {
        guard Endpoint.isBearerSession else { return url }
        for attempt in 0...retryDelaysNs.count {
            if attempt > 0 { try? await Task.sleep(nanoseconds: retryDelaysNs[attempt - 1]) }
            if let token = await TokenManager.shared.oneTimeLoginToken(baseURL: apiBase) {
                return Endpoint.dashboardURL(url, finishLoginToken: token)
            }
            // The refresh token was rejected and the session cleared, so open the login page
            if !Endpoint.isBearerSession { return url }
        }
        return nil
    }
}

class HomeViewController: UIViewController {
    
    private var wkWebView: WKWebView!
    private var loadingObservation: NSKeyValueObservation?
    private var isWebpageLoaded = false
    // Weak, so it clears itself once the alert closes (or if it never appeared)
    private weak var loginRetryAlert: UIAlertController?
    // The dashboard keeps its own login: back after this long, check it's still logged in
    private static let dashboardLoginCheckAfterAway: TimeInterval = 10 * 60
    private var backgroundedAt: Date?
    private var dashboardLoadedInBackground = false
    // Only the most recently started dashboard load opens its page
    private var dashboardLoadID = 0
    private lazy var lampAPI: NetworkingAPI = {
        return NetworkConfig.networkingAPI()
    }()
//    var lastLoadedURL: URL?
    private lazy var speechRecognizer: SpeechRecognizer =
    {
        SpeechRecognizer()
    }()
    var feedURLToLoad: URL?
    //var loginSubscriber: AnyCancellable?
    //var isHomePageLoaded = false
    //@IBOutlet weak var containerView: UIView!
    private lazy var indicator: UIActivityIndicatorView  = {
        let progressView = UIActivityIndicatorView(style: UIActivityIndicatorView.Style.large)
        progressView.hidesWhenStopped = true
        progressView.translatesAutoresizingMaskIntoConstraints = false
        return progressView
    }()
    
    private var lampDashboardURLwithToken: URL {
        let urlString = LampURL.dashboardDigitalURLText
        // Bearer users log in with a one-time token instead (DashboardLogin)
        if !Endpoint.isBearerSession, let base64token = Endpoint.getURLToken() {
            return URL(string: urlString + "?a=" + base64token)!
        }
        return LampURL.dashboardDigital
    }
    
    lazy var scheduleHandler: ActivityLocalNotification = {
        return ActivityLocalNotification()
    }()
    var tappedActivityURL: URL? {
        didSet {
            guard let pageURL = tappedActivityURL else {return}
            // Not loaded yet on launch from a notification; loadWebPage opens it
            guard isViewLoaded else {
                feedURLToLoad = pageURL
                return
            }
            wkWebView.endEditing(true)
            indicator.startAnimating()
            view.bringSubviewToFront(indicator)
            Task { @MainActor in
                await self.loadDashboard(pageURL)
            }
            
        }
    }
    
    func tappedWidget() {
        
        guard let participantId = User.shared.userId else {
            return
        }
        let urlstring = LampURL.dashboardDigitalURLText + "participant/\(participantId)/feed"
        
        guard isWebpageLoaded == true else {
            feedURLToLoad = URL(string: urlstring)
            return
        }
        wkWebView.evaluateJavaScript("window.location.href='\(urlstring)';") { obbj ,error in
            self.wkWebView.evaluateJavaScript("window.location.reload()")
        }

//        guard let pageURL = URL(string: urlstring) else {return}
//        wkWebView.endEditing(true)
//        indicator.startAnimating()
//        view.bringSubviewToFront(indicator)
//        DispatchQueue.main.async {
//            self.wkWebView.load(URLRequest(url: pageURL))
//        }
    }
    
    override func loadView() {
        super.loadView()
        self.loadWebView()
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        let appState = UIApplication.shared.applicationState
        if appState != UIApplication.State.background {
            loadWebPage()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(appDidActive(_:)),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground(_:)),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reachabilityChanged(note:)), name: NSNotification.Name(rawValue: "Reachability"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleSessionExpired(_:)),
                                               name: .lampSessionExpired, object: nil)
    }

    /// The session can no longer be renewed (TokenManager posted
    /// .lampSessionExpired after the refresh token was rejected): clear login
    /// state and reload, so the web view returns to the login page instead of
    /// sitting on a dead session with unauthenticated uploads.
    @objc
    func handleSessionExpired(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            User.shared.logout()
            self?.loadWebPage()
        }
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Hide the navigation bar on the this view controller
        self.navigationController?.setNavigationBarHidden(true, animated: animated)
    }
    
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        scheduleHandler.refreshActivities()
    }
    
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Show the navigation bar on other view controllers
        self.navigationController?.setNavigationBarHidden(false, animated: animated)
    }
    
    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        LeakAvoider.cleanCache()
        printError("Stopping sensors for a while due to memory warning")
    }

    deinit {
        wkWebView.stopLoading()
        NotificationCenter.default.removeObserver(self, name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSNotification.Name(rawValue: "Reachability"), object: nil)
        
        wkWebView.configuration.userContentController.removeScriptMessageHandler(forName: ScriptMessageHandler.login.rawValue)
        wkWebView.configuration.userContentController.removeScriptMessageHandler(forName: ScriptMessageHandler.logout.rawValue)
    }
    
    @objc func reachabilityChanged(note: Notification) {
        if isWebpageLoaded == false && !indicator.isAnimating {
            loadWebPage()
        }
    }
}

// MARK: - private

private extension HomeViewController {
    
    @objc func appDidActive(_ notification: Notification) {
        
        NotificationHelper.shared.removeAllExpiredNotifications()
        if isWebpageLoaded == false && !indicator.isAnimating {
            loadWebPage()
        } else {
            let loadedInBackground = Endpoint.isBearerSession && dashboardLoadedInBackground
            let awayLong = Endpoint.isBearerSession && wasAwayLong()
            backgroundedAt = nil
            Task { @MainActor in
                // The open dashboard is still logged in the old way: reload it
                if await DashboardLogin.upgradeIfNeeded() {
                    loadWebPage()
                } else if loadedInBackground && !indicator.isAnimating {
                    // Opened during a background launch, so the participant hasn't seen it yet
                    loadWebPage()
                } else if awayLong, !indicator.isAnimating, await dashboardLoginLapsed(), !indicator.isAnimating {
                    // Back after a while and the dashboard's own login has lapsed: log it in again
                    loadWebPage()
                }
            }
        }
        
        if User.shared.isLogin() == true, let loginInfo = User.shared.loginInfo {
            let messageInfo: [String: Any] = [IOSCommands.login : loginInfo, "timestamp" : Date().timeInMilliSeconds]
            WatchSessionManager.shared.updateApplicationContext(applicationContext: messageInfo)
        } else {
            let messageInfo: [String: Any] = [IOSCommands.logout : true]
            WatchSessionManager.shared.updateApplicationContext(applicationContext: messageInfo)
        }
    }
    
    @objc func appDidEnterBackground(_ notification: Notification) {
        backgroundedAt = Date()
    }

    func wasAwayLong() -> Bool {
        guard let backgroundedAt = backgroundedAt else { return false }
        return Date().timeIntervalSince(backgroundedAt) > Self.dashboardLoginCheckAfterAway
    }

    /// Asks the server from inside the web view, so it checks the dashboard's own
    /// login. True only for a definite 401: offline or other errors leave the page alone
    @MainActor
    func dashboardLoginLapsed() async -> Bool {
        guard let url = URL(string: LampURL.baseURLString)?.appendingPathComponent("session-info") else {
            return false
        }
        let script = "const response = await fetch(url, {credentials: 'include'}); return response.status"
        return await withCheckedContinuation { continuation in
            wkWebView.callAsyncJavaScript(script, arguments: ["url": url.absoluteString], in: nil, in: .page) { result in
                let status = (try? result.get()) as? Int
                continuation.resume(returning: status == 401)
            }
        }
    }

    func loadWebView() {
        
        wkWebView = makeWebView()
        wkWebView.navigationDelegate = self
        wkWebView.uiDelegate = self
        
        self.view = UIView()
        self.view.backgroundColor = .systemBackground
        
        self.view.addSubview(wkWebView)
        wkWebView.scrollView.backgroundColor = .systemBackground
        wkWebView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            wkWebView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wkWebView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            wkWebView.rightAnchor.constraint(equalTo: view.rightAnchor),
            wkWebView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)])
        //wkWebView.scrollView.contentInsetAdjustmentBehavior = .never
        //wkWebView.addSubview(indicator)
        self.view.addSubview(indicator)
//        
//        let button = UIButton()
//        button.setTitle("Retry", for: .normal)
//        button.frame = CGRect(x: 0, y: 0, width: 100, height: 20)
//        view.addSubview(button)
//        NSLayoutConstraint.activate([
//            button.leadingAnchor.constraint(equalTo: view.leadingAnchor),
//            button.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor)])
//        button.addTarget(self, action: #selector(retry), for: UIControl.Event.touchUpInside)
//        button.layer.zPosition = 100
//        
        NSLayoutConstraint.activate([indicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                     indicator.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
        //To show activity indicator when webview is Loading..
        loadingObservation = wkWebView.observe(\.isLoading, options: [.new, .old]) { [weak self] (_, change) in
            guard let strongSelf = self else { return }
            
            let new = change.newValue!
            let old = change.oldValue!
            
            if new && !old {
                // strongSelf.view.addSubview(strongSelf.indicator)
                strongSelf.indicator.startAnimating()
                //NSLayoutConstraint.activate([strongSelf.indicator.centerXAnchor.constraint(equalTo: strongSelf.view.centerXAnchor),
                //                             strongSelf.indicator.centerYAnchor.constraint(equalTo: strongSelf.view.centerYAnchor)])
                //strongSelf.wkWebView.bringSubviewToFront(strongSelf.indicator)
                strongSelf.view.bringSubviewToFront(strongSelf.indicator)
            }
            else if !new && old {
                strongSelf.indicator.stopAnimating()
                // strongSelf.indicator.removeFromSuperview() we should not remove because we have to show again when reload
            }
        }
        
    }
    
//    @objc
//    private func retry() {
//        if let lastLoadedURL {
//            wkWebView.load(URLRequest(url: lastLoadedURL))
//        }
//    }
    func loadWebPage() {
        guard User.shared.isLogin() == true else {
            wkWebView.load(URLRequest(url: LampURL.dashboardDigital))
            return
        }
        let feedURL = feedURLToLoad
        feedURLToLoad = nil
        Task { @MainActor in
            // Upgrade first so the URL matches the resulting login type
            await DashboardLogin.upgradeIfNeeded()
            await loadDashboard(feedURL ?? lampDashboardURLwithToken)
        }
    }

    /// Opens the dashboard logged in. If the login link can't be fetched, offers a retry.
    /// The spinner runs during the fetch, so foreground and reachability reloads wait for it.
    @MainActor
    func loadDashboard(_ pageURL: URL) async {
        dashboardLoadID += 1
        let loadID = dashboardLoadID
        indicator.startAnimating()
        view.bringSubviewToFront(indicator)
        let url = await DashboardLogin.url(for: pageURL)
        // A newer load (such as a notification tap) started while this one fetched its login link
        guard loadID == dashboardLoadID else { return }
        guard let url = url else {
            indicator.stopAnimating()
            showLoginRetryAlert(for: pageURL)
            return
        }
        // A foreground or reachability reload got through while the alert was up
        loginRetryAlert?.dismiss(animated: true)
        dashboardLoadedInBackground = UIApplication.shared.applicationState == .background
        wkWebView.load(URLRequest(url: url))
    }

    func showLoginRetryAlert(for pageURL: URL) {
        // Launch and foreground can both get here right after an upgrade: show one alert
        guard loginRetryAlert == nil else { return }
        let alert = UIAlertController(title: "alert.lamp.title".localized, message: "error.network.generic".localized, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "alert.button.cancel".localized, style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(title: "alert.button.retry".localized, style: .default, handler: { _ in
            Task { @MainActor in await self.loadDashboard(pageURL) }
        }))
        loginRetryAlert = alert
        present(alert, animated: true, completion: nil)
    }
    
    func makeWebView() -> WKWebView {
        let preferences = WKPreferences()
        preferences.javaScriptCanOpenWindowsAutomatically = true
        
        
        let configuration = WebConfiguration.getWebViewConfiguration()
        configuration.processPool = WebViewStorage.shared.processPool
        configuration.preferences = preferences
        configuration.websiteDataStore = WebViewStorage.shared.dataStore
        //configuration.websiteDataStore = WKWebsiteDataStore.default()
        //configuration.userContentController.add(self, name: ScriptMessageHandler.login.rawValue)
        //configuration.userContentController.add(self, name: ScriptMessageHandler.logout.rawValue)
        
        configuration.userContentController.add(LeakAvoider(delegate:self), name: ScriptMessageHandler.login.rawValue)
        configuration.userContentController.add(LeakAvoider(delegate:self), name: ScriptMessageHandler.logout.rawValue)
        configuration.userContentController.add(LeakAvoider(delegate:self), name: ScriptMessageHandler.renewToken.rawValue)
        configuration.userContentController.add(LeakAvoider(delegate:self), name: ScriptMessageHandler.allowSpeech.rawValue)
        configuration.userContentController.add(LeakAvoider(delegate:self), name: "loadchecker")
        let source = """
function captureDivs() {
    var divs = document.getElementsByTagName("div");
    window.webkit.messageHandlers.loadchecker.postMessage(divs.length);
}
window.onload = captureDivs;
"""
        let userScript = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        configuration.userContentController.addUserScript(userScript)
        
//        //to read console logs
//        // inject JS to capture console.log output and send to iOS
//        let source = "function captureLog(msg) { window.webkit.messageHandlers.logHandler.postMessage(msg); } window.console.log = captureLog;"
//        let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false)
//        configuration.userContentController.addUserScript(script)
//        // register the bridge script that listens for the output
//        configuration.userContentController.add(self, name: "logHandler")
        
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        return webView
    }
    
    func performOnLogin() {
        
        printToFile("\nperformOnLogin")
        LMSensorManager.shared.checkIsRunning()
        
        //call lamp.analytics for login
        let deviceToken = UserDefaults.standard.deviceToken
        guard let participantId = User.shared.userId else { return }
        
        let tokenInfo = DeviceInfoWithToken(deviceToken: deviceToken, userAgent: UserAgent.defaultAgent, action: SensorType.AnalyticAction.login.rawValue)
        let event = SensorEvent(timestamp: Date().timeInMilliSeconds, sensor: SensorType.lamp_analytics.lampIdentifier, data: tokenInfo)
        
        let endPoint =  String(format: Endpoint.participantSensorEvent.rawValue, participantId)
        let data = RequestData(endpoint: endPoint, requestTye: HTTPMethodType.post, data: event)
        lampAPI.makeWebserviceCall(with: data) { (response: Result<EmptyResponse>) in
            switch response {
            case .failure(let error):
                printError("loginSensorEventCreate error \(error.localizedDescription)")
            case .success:
                break
            }
            self.scheduleHandler.refreshActivities()
        }
    }
    
    func performOnLogout() {
        
        LeakAvoider.cleanCache()
        //send lamp.analytics for logout
        guard let _ = Endpoint.getAuthHeader(), let participantId = User.shared.userId else {
            NotificationHelper.shared.removeAllNotifications()
            User.shared.logout()
            return
        }
        let tokenInfo = DeviceInfoWithToken(deviceToken: nil, userAgent: UserAgent.defaultAgent, action: SensorType.AnalyticAction.logout.rawValue)
        let event = SensorEvent(timestamp: Date().timeInMilliSeconds, sensor: SensorType.lamp_analytics.lampIdentifier, data: tokenInfo)
        let endPoint =  String(format: Endpoint.participantSensorEvent.rawValue, participantId)
        let data = RequestData(endpoint: endPoint, requestTye: HTTPMethodType.post, data: event)
        lampAPI.makeWebserviceCall(with: data) { (response: Result<EmptyResponse>) in
            NotificationHelper.shared.removeAllNotifications()
            User.shared.logout()
        }
    }
    
}

extension HomeViewController: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil && navigationAction.request.url != nil {
            UIApplication.shared.open(navigationAction.request.url!)
        }
        return nil
    }
}
// MARK: - WKNavigationDelegate


extension HomeViewController: WKNavigationDelegate {
    
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // we are getting this call back even if the page is not loaded. we can reproduce it by on/off the wifi frequently while loading page.#651
        indicator.stopAnimating()
    }
//    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
//                  decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
//
//        if let url = navigationAction.request.url {
//            print("User tapped link or navigating to URL: \(url.absoluteString)")
//            lastLoadedURL = url
//        }
//
//        // Allow navigation
//        decisionHandler(.allow)
//    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        print("webview failed \(error)")
        indicator.stopAnimating()
    }
    
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == -999 { return }
        let msg: String
        if (error as NSError).code == -1001 { // TIMED OUT:
            // CODE to handle TIMEOUT
            msg = "error.network.timeout".localized
        } else if (error as NSError).code == -1003 { // SERVER CANNOT BE FOUND
            // CODE to handle SERVER not found
            msg = "error.server.notresponding".localized
        } else if (error as NSError).code == -1100 { // URL NOT FOUND ON SERVER
            // CODE to handle URL not found
            msg = "error.invalid.url".localized
        } else {
            msg = "error.network.generic".localized
        }
        
        let alert = UIAlertController(title: "alert.lamp.title".localized, message: msg, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "alert.button.cancel".localized, style: .cancel, handler: { action in
           }))
        alert.addAction(UIAlertAction(title: "alert.button.retry".localized, style: .default, handler: { action in
            self.loadWebPage()
        }))
        self.present(alert, animated: true, completion: nil)
    }
}

// MARK: - WKScriptMessageHandler

extension HomeViewController: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
//        if message.name == "logHandler" {
//            print("CONSOLE LOG: \(message.body)")
//        }
        print("message.name = \(message.name)")
        if message.name == ScriptMessageHandler.login.rawValue {
            isWebpageLoaded = true // we will get this event, not only while login but also when relaunch the app (login will happen when launch home page with authToken). so this is the safe place to set the flag. Only issue is, if user is with login pagewhich is handled seperatly using div count. #651
            
            guard let dictBody = message.body as? [String: Any] else {
                printError("Message body not in expected format.")
                return
            }
            //read token. it will be in the format of UserName:Password
            guard
                let idObjectDict = dictBody[ScriptMessageKey.identityObject.rawValue] as? [String: Any],
                let userID = idObjectDict["id"] as? String  else { return }
            
            let bearerAccessToken = (dictBody[ScriptMessageKey.accessToken.rawValue] as? String)
            let bearerRefreshToken = (dictBody[ScriptMessageKey.refreshToken.rawValue] as? String)
            // Session logins also carry the password for old store apps; this app uses the tokens instead
            let isSessionLogin = (dictBody[ScriptMessageKey.authScheme.rawValue] as? String) == "session" &&
                bearerAccessToken != nil && bearerRefreshToken != nil
            let basicAuthToken = isSessionLogin ? nil : (dictBody[ScriptMessageKey.authorizationToken.rawValue] as? String)
            // Only arm bearer/refresh mode for a complete mobile-token PAIR that
            // is a PURE session login (no Basic authorizationToken present). A
            // payload that also carries username:password (e.g. an external-JWT
            // dashboard) stays on Basic and must NOT enable the 401-refresh path,
            // which would force a logout if that server has no refresh endpoint.
            // Otherwise clear any stale pair left by a previous session.
            // Persist to disk SYNCHRONOUSLY (the Networking gate reads disk);
            // the actor Task only syncs TokenManager's in-memory copy.
            if let bearerAccessToken, let bearerRefreshToken, (basicAuthToken ?? "").isEmpty {
                Endpoint.setBearerRefreshToken(bearerRefreshToken)
                Task {
                    await TokenManager.shared.updateTokens(access: bearerAccessToken, refresh: bearerRefreshToken)
                }
            } else {
                Endpoint.clearBearerTokens()
                Task {
                    await TokenManager.shared.updateTokens(access: nil, refresh: nil)
                }
            }
            //read langiuage
//            let script = "localStorage.getItem(\"\(key)\")"
//            wkWebView.evaluateJavaScript(script) { (jsonText, error) in
//                if let error = error {
//                    print ("localStorage.getitem('token') failed due to \(error)")
//                    assertionFailure()
//                }
//                print("localStorage jsonText = \(jsonText)")
//            }
            
            
            let serverAddress = dictBody[ScriptMessageKey.serverAddress.rawValue] as? String
            
//            let base64Token = token.data(using: .utf8)?.base64EncodedString()
//            Endpoint.setSessionKey(base64Token)
            let base64BasicToken = basicAuthToken?.data(using: .utf8)?.base64EncodedString()
            Endpoint.setBase64BasicAuth(base64BasicToken)
            
            if let bearerAccessToken, (basicAuthToken ?? "").isEmpty {
                Endpoint.setToken(bearerAccessToken, for: .bearer)
            } else if let base64BasicToken {
                Endpoint.setToken(base64BasicToken, for: .basic)
            }
            
            let serverAddressValue = serverAddress ?? ""
            
            let withOutHttp = serverAddressValue.cleanHostName()

            if let basicAuthToken {
                //store url token to load dashboarn on next launch
                let uRLToken = "\(basicAuthToken):\(withOutHttp)"//UserName:Password:ServerAddress
                let base64URLToken = uRLToken.data(using: .utf8)?.base64EncodedString()
                Endpoint.setURLToken(base64URLToken)

                let (username, password) = basicAuthToken.makeTwoPiecesUsing(seperator: ":")
                User.shared.login(userID: userID, username: username, password: password, serverAddress: serverAddress)
            } else if bearerAccessToken != nil {
                // Session login: no basic credentials, but the native user
                // session must still be established — without userID and
                // serverAddress, sensors never start, uploads have no
                // participant, and relaunch lands on the login page.
                User.shared.login(userID: userID, username: nil, password: nil, serverAddress: serverAddress)
            }

            //Inform watch the login info
            if let dictInfo = User.shared.loginInfo {
                let messageInfo: [String: Any] = [IOSCommands.login: dictInfo, "timestamp" : Date().timeInMilliSeconds]
                WatchSessionManager.shared.updateApplicationContext(applicationContext: messageInfo)
            }
            performOnLogin()
        } else if message.name == ScriptMessageHandler.logout.rawValue {
            let messageInfo: [String: Any] = [IOSCommands.logout: true, "timestamp" : Date().timeInMilliSeconds]
            WatchSessionManager.shared.updateApplicationContext(applicationContext: messageInfo)
            performOnLogout()
        } else if message.name == "loadchecker" { //#651
            guard let divCount = message.body as? Int else {
                return
            }
            if divCount > 0 {
                isWebpageLoaded = true
            }
        } else if message.name == ScriptMessageHandler.renewToken.rawValue {
            guard let dictBody = message.body as? [String: Any] else {
                printError("Message body not in expected format.")
                return
            }
            let bearerAccessToken = (dictBody[ScriptMessageKey.accessToken.rawValue] as? String)
            let bearerRefreshToken = (dictBody[ScriptMessageKey.refreshToken.rawValue] as? String)
            // Merge whatever arrived: a missing field must NOT wipe the stored
            // value (the refresh token is single-use — wiping it disarms
            // refresh permanently; see TokenManager.applyRotation).
            if bearerAccessToken != nil || bearerRefreshToken != nil {
                Task {
                    await TokenManager.shared.applyRotation(access: bearerAccessToken, refresh: bearerRefreshToken)
                }
            }
        } else if message.name == ScriptMessageHandler.allowSpeech.rawValue {
            Task { @MainActor in
                
                do {
                    try await speechRecognizer.getPermissions()
                } catch let error {
                    print("speechRecognizer error \(error.localizedDescription)")
                    return
                }
            }

        }
    }
}

