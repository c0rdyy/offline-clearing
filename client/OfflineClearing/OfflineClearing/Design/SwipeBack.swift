// Возврат свайпом от левого края на iPhone.
//
// У экранов своя шапка, поэтому системная панель навигации скрыта. Вместе с ней iOS
// отключает жест возврата. Здесь он включается снова на всех экранах, кроме корневых.
#if os(iOS)
import UIKit

extension UINavigationController: UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer == interactivePopGestureRecognizer ? viewControllers.count > 1 : true
    }
}
#endif
