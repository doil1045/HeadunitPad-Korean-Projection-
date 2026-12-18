//
//  AppDelegate.swift
//  HeadunitPad
//
//  iOS 12-compatible single-window application lifecycle.
//

import UIKit

@UIApplicationMain
class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        let appWindow = UIWindow(frame: UIScreen.main.bounds)
        appWindow.rootViewController = MainViewController()
        appWindow.backgroundColor = UIColor.black
        appWindow.makeKeyAndVisible()
        window = appWindow
        return true
    }
}
