import SwiftUI
import UIKit

// Resolve the real containing UIKit tab stack; never search another scene or
// repair titles. Independent SwiftUI/modal navigation keeps NavigationLink.
@MainActor enum TabNavigation {
    static func owner(of controller:UIViewController)->UINavigationController? {
        guard let navigation=controller.navigationController,
              let tabs=navigation.tabBarController,
              tabs.viewControllers?.contains(where:{$0 === navigation}) == true else{return nil}
        return navigation
    }
    static func push<Destination:View>(_ destination:Destination,on navigation:UINavigationController,onPop:@escaping()->Void = {}) {
        let host=TabNavigationHostingController(rootView:AnyView(destination.environment(\.tabNavigationDismiss,{[weak navigation] in
            navigation?.popViewController(animated:true)
        })),onPop:onPop)
        navigation.pushViewController(host,animated:true)
    }
}
private struct TabNavigationDismissKey:EnvironmentKey {static let defaultValue:(()->Void)?=nil}
extension EnvironmentValues {
    var tabNavigationDismiss:(()->Void)? {
        get{self[TabNavigationDismissKey.self]}
        set{self[TabNavigationDismissKey.self]=newValue}
    }
}
private final class TabNavigationHostingController:UIHostingController<AnyView> {
    private let onPop:()->Void
    init(rootView:AnyView,onPop:@escaping()->Void) {self.onPop=onPop;super.init(rootView:rootView)}
    @MainActor required dynamic init?(coder:NSCoder) {fatalError("init(coder:) has not been implemented")}
    private var wasAttached=false
    override func didMove(toParent parent:UIViewController?) {
        super.didMove(toParent:parent)
        if parent != nil {wasAttached=true}
        else if wasAttached {wasAttached=false;onPop()}
    }
}
@MainActor private final class TabNavigationContext:ObservableObject {
    weak var navigation:UINavigationController?
    @Published var usesUIKit=false
    var pushed=false
    func resolve(_ controller:UIViewController) {
        let owner=TabNavigation.owner(of:controller)
        navigation=owner
        if usesUIKit != (owner != nil) {usesUIKit=owner != nil}
    }
}
private struct TabNavigationResolver:UIViewControllerRepresentable {
    let context:TabNavigationContext
    func makeUIViewController(context:Context)->Resolver {Resolver(self.context)}
    func updateUIViewController(_ controller:Resolver,context:Context) {controller.resolveLater()}
    final class Resolver:UIViewController {
        let context:TabNavigationContext
        init(_ context:TabNavigationContext) {self.context=context;super.init(nibName:nil,bundle:nil)}
        required init?(coder:NSCoder) {fatalError("init(coder:) has not been implemented")}
        override func loadView() {view=UIView();view.isUserInteractionEnabled=false;view.accessibilityElementsHidden=true}
        override func didMove(toParent parent:UIViewController?) {super.didMove(toParent:parent);resolveLater()}
        override func viewDidAppear(_ animated:Bool) {super.viewDidAppear(animated);resolveLater()}
        func resolveLater() {DispatchQueue.main.async {[weak self] in guard let self else{return};self.context.resolve(self)}}
    }
}
struct TabSafeNavigationLink<Label:View,Destination:View>:View {
    private let destination:()->Destination
    private let label:()->Label
    private let isActive:Binding<Bool>?
    @StateObject private var context=TabNavigationContext()
    init(@ViewBuilder destination:@escaping()->Destination,@ViewBuilder label:@escaping()->Label) {
        self.destination=destination;self.label=label;isActive=nil
    }
    init(isActive:Binding<Bool>,@ViewBuilder destination:@escaping()->Destination,@ViewBuilder label:@escaping()->Label) {
        self.destination=destination;self.label=label;self.isActive=isActive
    }
    var body:some View {
        Group {
            if context.usesUIKit {
                Button(action:push) {
                    HStack {label().foregroundStyle(.primary);Spacer();Image(systemName:"chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)}
                }
            } else if let isActive {
                NavigationLink(isActive:isActive,destination:destination,label:label)
            } else {
                NavigationLink(destination:destination,label:label)
            }
        }
        .background(TabNavigationResolver(context:context).frame(width:0,height:0))
        .onChange(of:isActive?.wrappedValue) {active in if active == true {push()}}
        .onChange(of:context.usesUIKit) {ready in if ready,isActive?.wrappedValue == true {push()}}
    }
    private func push() {
        guard let navigation=context.navigation,!context.pushed else{return}
        context.pushed=true;isActive?.wrappedValue=true
        TabNavigation.push(destination(),on:navigation) {
            context.pushed=false;isActive?.wrappedValue=false
        }
    }
}
extension TabSafeNavigationLink where Label == Text {
    init(_ title:LocalizedStringKey,@ViewBuilder destination:@escaping()->Destination) {self.init(destination:destination,label:{Text(title)})}
    init<S:StringProtocol>(_ title:S,@ViewBuilder destination:@escaping()->Destination) {self.init(destination:destination,label:{Text(String(title))})}
}

