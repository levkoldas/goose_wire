namespace expanding;
struct Grow<T> { next: Grow<T[]>? }
struct Rotate<X, Y> { advance: Rotate<Y[], X>? }
struct Phantom<T> { value: u8 }
struct Hidden<T> { wrapped: Phantom<Hidden<T[]>> }
struct Forward<T> { value: const T }
struct Indirect<T> { wrapped: Forward<Indirect<T[]>>? }
