// Удобства управления (по просьбе после проверки нового дизайна).
// iPhone: свайп от левого края возвращает назад. Системная панель навигации скрыта
// (у экранов своя шапка из макета), а вместе с ней iOS выключает и этот жест;
// здесь он включается обратно на всех экранах, кроме корневых.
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
