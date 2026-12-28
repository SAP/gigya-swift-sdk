//
//  PluginWebBridge.swift
//  Gigya
//
//  Created by Shmuel, Sagi on 19/08/2019.
//  Copyright © 2019 Gigya. All rights reserved.
//

import WebKit

/**
 The `GigyaWebBridge` acts as the optimal bridge between the Gigya webSdk and the iOS sdk. Supporting complex flows such as screensets, saml etc.
 */

open class GigyaWebBridge<T: GigyaAccountProtocol>: NSObject, WKScriptMessageHandler {

    let config: GigyaConfig

    let persistenceService: PersistenceService

    let sessionService: SessionServiceProtocol

    let businessApiService: BusinessApiServiceProtocol
    
    let interruptionManager: WebBridgeInterruptionResolverFactoryProtocol

    let contentController = WKUserContentController()

    var webView: WKWebView?
    var viewController: UIViewController?

    let JSEventHandler = "gsapi"
    var baseURL: String {
        return config.webViewBaseURL
    }

    var completion: (GigyaPluginEvent<T>) -> Void = { _ in }

    // MARK: - webBridge triggers
    let showSpinner = "gigya._.plugins.instances.pluginContainer.dimScreenSet()"
    let hideSpinner = "gigya._.plugins.instances.pluginContainer.undimScreenSet()"

    // MARK: - initialization
    public init(config: GigyaConfig, persistenceService: PersistenceService, sessionService: SessionServiceProtocol, businessApiService: BusinessApiServiceProtocol, interruptionManager: WebBridgeInterruptionResolverFactoryProtocol) {
        self.config = config
        self.persistenceService = persistenceService
        self.sessionService = sessionService
        self.businessApiService = businessApiService
        self.interruptionManager = interruptionManager

        super.init()
    }

    /**
     Attch `WKWebView` object to the webBridge instance.

     - Parameter webView:   Your `WKWebView` object.
     - Parameter viewController:  Shown view controller.
     - Parameter pluginEvent:  Plugin completion `GigyaPluginEvent<T>`.

     */


    open func attachTo(webView: WKWebView, viewController: UIViewController, pluginEvent: @escaping (GigyaPluginEvent<T>) -> Void) {
        guard let apikey = config.apiKey else { return }

        businessApiService.getTrustedDomain()

        let contentController = webView.configuration.userContentController

        self.webView = webView
        self.viewController = viewController
        self.completion = pluginEvent


        let JSInterface = getJSInterface(apikey: apikey)

        if #available(iOS 14.0, *) {
            let userScript = WKUserScript(source: JSInterface, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
            contentController.addUserScript(userScript)

            contentController.add(self, contentWorld: .page, name: JSEventHandler)
        } else {
            let userScript = WKUserScript(source: JSInterface, injectionTime: .atDocumentStart, forMainFrameOnly: false)
            contentController.addUserScript(userScript)

            contentController.add(self, name: JSEventHandler)
        }

        GigyaLogger.log(with: self, message: "JS Interface:\n\(JSInterface)")
        
        #if compiler(>=5.8) && DEBUG
            if #available(iOS 16.4, *), GigyaLogger.isDebug() {
                self.webView?.isInspectable = true
            }
        #endif

    }

    func load(html: String) {
        webView?.loadHTMLString(html, baseURL: URL(string: baseURL))
    }

    // MARK: - JS Interface

    /**
     Get the JS interface declaretion needed for injection.
     Without correctly declaring the JS interface the web JS plugin would not be able to bridge communicate with the application.
     */
    private func getJSInterface(apikey: String) -> String {
        // List of available JS communication features - not all are used.
        let JSFeatures =  ["is_session_valid","send_request","send_oauth_request","get_ids","on_plugin_event","on_custom_event",
                           "register_for_namespace_events","on_js_exception","on_js_log","clear_session"];

        // Declare the JS interface.
        let JSInterface =  """
        window.__gigAPIAdapterSettings = {
        getAdapterName: function() { return 'mobile'; },
        getAPIKey: function() { return '\(apikey)'; },
        getFeatures: function() { return '\(JSFeatures)';},
        getSettings: function() { return '{"logLevel":"error"}';},
        sendToMobile: function(action,method,queryStringParams) {
        var postObject = {
        action: action,
        method: method,
        params: queryStringParams
        };
        window.webkit.messageHandlers.\(JSEventHandler).postMessage(postObject); return true; }
        }
        """
        return JSInterface
    }

    // MARK: - WKScriptMessageHandler protocol

    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let origin = message.frameInfo.securityOrigin
        let host = origin.host.lowercased()
        let isTrusted = (config.trustedWebDomains).contains { domain in
            let domain = domain.lowercased()
            return domain.contains(".") && (host == domain || host.hasSuffix("." + domain))
        }
        guard origin.protocol == "https", origin.port == 0 || origin.port == 443, !host.isEmpty, isTrusted else {
            GigyaLogger.log(with: self, message: "WKScriptMessage: rejected untrusted frame origin")
            return
        }

        // Parse message.
        guard let messageMap = message.body as? [String:Any] else {
            GigyaLogger.log(with: self, message:"WKScriptMessage: error - failed to parse message")
            return
        }
        // Parse action & parameters.
        GigyaLogger.log(with: self, message: "WKScriptMessage:\n\(messageMap)")
        guard let data = messageMap["params"] as? String, let action = messageMap["action"] as? String else {
            GigyaLogger.log(with: self, message:"WKScriptMessage: error - failed to parse action & paramters")
            return
        }
        // Parse JS callback id.
        guard let callbackId = data["callbackID"] else {
            GigyaLogger.log(with: self, message:"WKScriptMessage: error - failed to parse callbackID")
            return
        }

        // Invoke action.
        switch action {
        case "get_ids":
            let ids = ["ucid": persistenceService.ucid ?? "","gcid": persistenceService.gmid ?? ""]
            invokeCallback(callbackId: callbackId, and: ids.asJson)
        case "is_session_valid":
            let isValid = sessionService.isValidSession()
            invokeCallback(callbackId: callbackId, and: "\(isValid)")
        case "send_request", "send_oauth_request":
            guard let apiMethod = messageMap["method"] as? String, let params = data["params"] else {
                GigyaLogger.log(with: self, message: "WKScriptMessage: error - failed to parse api method & request parameters")
                return
            }
            // Some API methods require different handling due to mobile relevant endpoint updates.
            let headers = data["headers"]?.asDictionary() ?? [:]
            mapSendRequest(callbackId: callbackId, apiMethod: apiMethod, params: params.asDictionary(), headers: headers)
        case "on_plugin_event":
            guard let params = data["params"]?.asDictionary() else { return }
            if let sourceContainerId = params["sourceContainerID"], !sourceContainerId.isEmpty {
                onPluginEvent(type: T.self, params: params)
            }
        default:
            break
        }
    }

    /**
     JS invocation of given result.
     */
    private func invokeCallback(callbackId: String, and result: String) {

        let JS = "gigya._.apiAdapters.mobile.mobileCallbacks['\(callbackId)'](\(result));"
        GigyaLogger.log(with: self, message: "invokeCallback:\n\(JS)")

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            if #available(iOS 14.0, *) {
                self.webView?.evaluateJavaScript(JS)
            } else {
                self.webView?.evaluateJavaScript(JS)
            }
        }
    }

    /**
     Show/Hide spinner.
     */
    private func spinner(show: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            if show {
                if #available(iOS 14.0, *) {
                    self.webView?.evaluateJavaScript(self.showSpinner, in: nil, in: .page)
                } else {
                    self.webView?.evaluateJavaScript(self.showSpinner)
                }
            } else {
                if #available(iOS 14.0, *) {
                    self.webView?.evaluateJavaScript(self.hideSpinner, in: nil, in: .page)
                } else {
                    self.webView?.evaluateJavaScript(self.hideSpinner)
                }
            }
        }
    }

    /**
     Delegate received error to client.
     JS invocation of given error result.
     */
    private func invokeError(callbackId: String, error: NetworkError) {
        switch error {
        case .gigyaError(let data):
            self.completion(.error(event: data.toDictionary()))
            self.invokeCallback(callbackId: callbackId, and: data.asJson())
        default:
            let dic: [String: Any] = ["errorCode": 400, "statusCode": 0]
            self.invokeCallback(callbackId: callbackId, and: dic.asJson)
            break
        }
    }

    /**
     Mapping received api method to the relevant "sendRequest" logic.
     */
    private func mapSendRequest(callbackId: String, apiMethod: String, params: [String: String], headers: [String: String]) {
        switch apiMethod {
        case GigyaDefinitions.API.socialLogin, GigyaDefinitions.API.accountsSocialLogin:
            sendOauthRequest(callbackId: callbackId, apiMethod: apiMethod, params: params)
        case GigyaDefinitions.API.register, GigyaDefinitions.API.login:
            sendLoginRequest(callbackId: callbackId, apiMethod: apiMethod, params: params)
        case GigyaDefinitions.API.addConnection, GigyaDefinitions.API.accountsAddConnection:
            sendAddConnectionRequest(callbackId: callbackId, params: params)
        case GigyaDefinitions.API.removeConnection:
            sendRemoveConnectionRequest(callbackId: callbackId, params: params)
        case GigyaDefinitions.API.logout:
            logout(callbackId: callbackId)
        default:
            sendRequest(callbackId: callbackId, apiMethod: apiMethod, params: params, headers: headers)
        }
    }

    /**
     Delegate received plugin events to client.
     */
    private func onPluginEvent<B>(type: B.Type, params: [String: String]) {
        if let eventName = params["eventName"] {
            switch eventName {
            case "beforeScreenLoad":
                completion(.onBeforeScreenLoad(event: params))
            case "afterScreenLoad":
                completion(.onAfterScreenLoad(event: params))
            case "beforeSubmit":
                completion(.onBeforeSubmit(event: params))
            case "submit":
                completion(.onSubmit(event: params))
            case "afterSubmit":
                completion(.onAfterSubmit(event: params))
            case "hide":
                handleOnHide(params: params)
            case "error":
                completion(.error(event: params))
            case "fieldChanged":
                completion(.onFieldChanged(event: params))
            case "beforeValidation":
                completion(.onBeforeValidation(event: params))
            case "afterValidation":
                completion(.onAfterValidation(event: params))
            default:
                break
            }
        }
    }
    
    private func handleOnHide(params: [String: String]) {
        if interruptionManager.resolverIsActive == false {
            completion(.onHide(event: params))
        }
    }

    /**
     Generic send request method.
     */
    private func sendRequest(callbackId: String, apiMethod: String, params: [String: String], headers: [String: String]) {

        GigyaLogger.log(with: self, message: "sendRequest: with apiMethod = \(apiMethod)")
        businessApiService.send(api: apiMethod, params: params, headers: headers) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let data):
                GigyaLogger.log(with: self, message: "sendRequest: success  = \(apiMethod)")
                // Mapping AnyCodable values. Otherwise we will crash in the JSON dictionary conversion.
                let mapped: [String: Any] = data.mapValues { value in return value.value }

                // check if it login request
                if (mapped["sessionInfo"] != nil) {
                    do {
                        let objData = try JSONSerialization.data(withJSONObject: mapped, options: .prettyPrinted)
                        let dataEncoded = try DecodeEncodeUtils.decode(fromType: T.self, data: objData)

                        self.businessApiService.accountService.account = dataEncoded
                        
                        self.interruptionManager.responseManager(apiMethod: apiMethod, params: params, data: dataEncoded, completion: self.completion)
                    } catch let error {
                        self.invokeError(callbackId: "internal", error: .jsonParsingError(error: error))
                        
                        GigyaLogger.log(with: self, message: "error with decode user object: \(error.localizedDescription)")
                    }
                }

                self.invokeCallback(callbackId: callbackId, and: mapped.asJson)
            case .failure(let error):
                GigyaLogger.log(with: self, message: "sendRequest: error:\n\(error.localizedDescription)")
                self.interruptionManager.interruptionHandler(error: error)
                self.invokeError(callbackId: callbackId, error: error)
            }
        }
    }


    /**
     Send a login/register request. Response data is typed to the current provided account.
     */
    private func sendLoginRequest(callbackId: String, apiMethod: String, params: [String: String]) {
        GigyaLogger.log(with: self, message: "sendLoginRequest: with params:\n\(params)")

        businessApiService.send(dataType: T.self, api: apiMethod, params: params) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let data):

                GigyaLogger.log(with: self, message: "sendOauthRequest success")
                let dataEncoded = try? DecodeEncodeUtils.encodeToDictionary(obj: data)
                self.invokeCallback(callbackId: callbackId, and: dataEncoded!.asJson)

                self.businessApiService.accountService.account = data

                self.interruptionManager.responseManager(apiMethod: apiMethod, params: params, data: data, completion: self.completion)
            case .failure(let error):
                GigyaLogger.log(with: self, message: "sendLoginRequest: error:\n\(error.localizedDescription)")
                self.interruptionManager.interruptionHandler(error: error)
                self.invokeError(callbackId: callbackId, error: error)
                
            }
        }
    }

    /**
     Send a request to add a social connection to the current active account/session.
     */
    private func sendAddConnectionRequest(callbackId: String, params: [String: String]) {
        GigyaLogger.log(with: self, message: "sendAddConnectionRequest: with params:\n\(params)")

        guard let providerToAdd = params["provider"] else { return }
        if let provider = GigyaSocialProviders(rawValue: providerToAdd) {
            businessApiService.addConnection(provider: provider, viewController: viewController!, params: params, dataType: T.self) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success:
                    GigyaLogger.log(with: self, message: "sendOauthRequest success")

                    self.completion(.onConnectionAdded)
                    self.sendUserInfo(callbackId: callbackId)
                case .failure(let error):
                    GigyaLogger.log(with: self, message: "sendOauthRequest: error:\n\(error.localizedDescription)")
                    self.invokeError(callbackId: callbackId, error: error)
                }
            }
        }
    }

    /**
     Send a request to remove a social connection from the current active account/session.
     */
    private func sendRemoveConnectionRequest(callbackId: String, params: [String: String]) {
        GigyaLogger.log(with: self, message: "sendRemoveConnectionRequest: with params:\n\(params)")

        if let provider = params["provider"], let _ = GigyaSocialProviders(rawValue: provider) {
            businessApiService.removeConnection(params: params) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let data):
                    GigyaLogger.log(with: self, message: "sendRemoveConnectionRequest success")
                    let mapped: [String: Any] = data.mapValues { value in return value.value }
                    self.invokeCallback(callbackId: callbackId, and: mapped.asJson)
                    self.completion(.onConnectionRemoved)
                case .failure(let error):
                    GigyaLogger.log(with: self, message: "sendRemoveConnectionRequest: error:\n\(error.localizedDescription)")
                    self.invokeError(callbackId: callbackId, error: error)
                }
            }
        }
    }

    /**
     Send a userInfo request for resolved the addConnection status.
     */
    private func sendUserInfo(callbackId: String) {
        businessApiService.send(api: "socialize.getUserInfo", params: [:]) { (result) in
            switch result {
            case .success(let data):
                let mapped: [String: Any] = data.mapValues { value in return value.value }

                self.invokeCallback(callbackId: callbackId, and: mapped.asJson)
            case .failure(let error):
                self.invokeError(callbackId: callbackId, error: error)
            }
        }
    }

    /**
     Send a social login request that is dependent on a specific social provider login process.
     */
    private func sendOauthRequest(callbackId: String, apiMethod: String, params: [String: String]) {
        GigyaLogger.log(with: self, message: "sendOauthRequest: with apiMethod = \(apiMethod)")

        guard let providerName = params["provider"] else { return }

        if let provider = GigyaSocialProviders(rawValue: providerName) {
            spinner(show: true)

            businessApiService.login(provider: provider, viewController: viewController!, params: params, dataType: T.self) { [weak self] result in
                guard let self = self else { return }

                self.spinner(show: false)

                switch result {
                case .success(let data):
                    GigyaLogger.log(with: self, message: "sendOauthRequest success")
                    
                    let dataEncoded = try? DecodeEncodeUtils.encodeToDictionary(obj: data)
                    self.invokeCallback(callbackId: callbackId, and: dataEncoded!.asJson)
                    
                    self.interruptionManager.responseManager(apiMethod: apiMethod, params: params, data: data, completion: self.completion)
                    
                case .failure(let data):
                    GigyaLogger.log(with: self, message: "sendOauthRequest: error:\n\(data.error.localizedDescription)")
                    
                    self.interruptionManager.interruptionHandler(error: data.error)
                    self.invokeError(callbackId: callbackId, error: data.error)
                }
            }
        }
    }

    public func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {

        let alertController = UIAlertController(title: message,
                                                message: nil,
                                                preferredStyle: .alert)

        alertController.addAction(UIAlertAction(title: "OK", style: .cancel) {
            _ in completionHandler()}
        )

        viewController?.present(alertController, animated: true, completion: nil)
    }

    private func logout(callbackId: String) {
        businessApiService.logout { (result) in
            switch result {
            case .success:
                let dic: [String: Any] = ["errorCode": 0, "statusCode": 0]
                self.invokeCallback(callbackId: callbackId, and: dic.asJson)
                self.completion(.onLogout)
            case .failure(let error):
                self.invokeError(callbackId: callbackId, error: error)
            }
        }
    }
    
    deinit {
        GigyaLogger.log(with: self, message: "deinit")
    }
}
