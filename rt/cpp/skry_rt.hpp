// skry_rt for C++23: make promises, `co_await` them, return them from coroutines, and use owners.

#pragma once

#include <atomic>
#include <expected>
#include <string_view>

#include "skryrt.hpp"

// Only if the compiler has coroutines
#if defined(__cpp_impl_coroutine)
#  include <coroutine>
#endif

namespace Skry {

// Why an awaited result has no value: the promise's `Failure`, or the result's own error.
template <class E> struct Error {
    Failure failure{};
    E error{};

    friend constexpr bool operator==(const Error &x, Failure f) { return x.failure == f; }
    friend constexpr bool operator==(const Error &x, E e)
        requires(!std::is_same_v<E, Failure>)
    {
        return x.failure == Failure{} && x.error == e;
    }
};

} // namespace Skry

namespace skry_rt {

// A pending promise and its resolver.
template <class P> struct Pending {
    P promise;
    SkryRt::Resolver resolver;
};

// Makes a pending `Skry::Promise<T>`. Empty if memory's out.
template <class T> Pending<Skry::Promise<T>> make(SkryRt::Runtime rt) {
    SkryRt::Resolver r{};
    Skry::Promise<uint8_t> p = rt.promise(sizeof(T), &r);
    return { { p.self, reinterpret_cast<const typename Skry::Promise<T>::Table *>(p.table) }, r };
}

// Makes a pending `Skry::Done`. Empty if memory's out.
inline Pending<Skry::Done> make_done(SkryRt::Runtime rt) {
    SkryRt::Resolver r{};
    Skry::Done d = rt.done(&r);
    return { d, r };
}

// Settles with a copy of `value`.
template <class T> void resolve(SkryRt::Resolver r, const T &value) { r.resolve(&value); }

// Settles a `Done`.
inline void resolve(SkryRt::Resolver r) {
    uint8_t none = 0;
    r.resolve(&none);
}

// Says why this task's call fails with error `name`. The next promise it settles passes it on.
inline void explain(SkryRt::Runtime rt, std::string_view name, std::string_view message) {
    rt.explain(name, message);
}

// Why error `name` happened, or empty. Clears it. Lasts until the next call.
inline std::string_view explanation(SkryRt::Runtime rt, std::string_view name) {
    return rt.explanation(name);
}

constexpr uint32_t closed_bit = 1u << 31;

inline void leave(SkryRt::Owner *o) {
    for (; o; o = o->parent) std::atomic_ref<uint32_t>(o->calls).fetch_sub(1, std::memory_order_release);
}

// False if `o` or a parent is closed. Call `leave` after each true.
inline bool enter(SkryRt::Owner *o) {
    if (o->parent && !enter(o->parent)) return false;
    std::atomic_ref<uint32_t> calls(o->calls);
    if ((calls.fetch_add(1, std::memory_order_acquire) & closed_bit) == 0) return true;
    calls.fetch_sub(1, std::memory_order_release);
    leave(o->parent);
    return false;
}

// Enters an owner until it goes out of scope.
class Entered {
public:
    explicit Entered(SkryRt::Owner *o) : o_(enter(o) ? o : nullptr) {}
    Entered(const Entered &) = delete;
    Entered &operator=(const Entered &) = delete;
    ~Entered() {
        if (o_) leave(o_);
    }
    explicit operator bool() const { return o_ != nullptr; }

private:
    SkryRt::Owner *o_;
};

#if defined(__cpp_impl_coroutine)

namespace detail {

// Resumes a coroutine once. Deletes itself when dropped.
struct Resume {
    std::coroutine_handle<> h;
    void operator()() { h.resume(); }
    static void destroy(Resume *r) { delete r; }
};

inline Skry::Fn<void (*)(void *)> resuming(std::coroutine_handle<> h) {
    return Skry::Fn<void (*)(void *)>::owned<&Resume::destroy>(new Resume{ h });
}

// A generated error code.
template <class T> concept ErrorCode = requires(T e) { skry_error(e); };

// What a coroutine giving `Promise<T>` returns, and what awaiting one gives.
template <class T> struct Shape {
    using Returned = decltype(Skry::idiom(std::declval<T>()));
    using Awaited = std::expected<Returned, Skry::Failure>;
    static Awaited given(T v) { return Skry::idiom(v); }
    static Awaited failed(Skry::Failure f) { return std::unexpected(f); }
};

template <ErrorCode E> struct Shape<E> {
    using Returned = std::expected<void, E>;
    using Awaited = std::expected<void, Skry::Error<E>>;
    static Awaited given(E e) {
        if (e != E()) return std::unexpected(Skry::Error<E>{ {}, e });
        return {};
    }
    static Awaited failed(Skry::Failure f) { return std::unexpected(Skry::Error<E>{ f, {} }); }
};

template <class E, class U> struct Shape<Skry::Result<E, U>> {
    using Returned = decltype(Skry::idiom(std::declval<Skry::Result<E, U>>()));
    using Awaited = std::expected<decltype(Skry::idiom(std::declval<U>())), Skry::Error<E>>;
    static Awaited given(Skry::Result<E, U> r) {
        if (r.error != E()) return std::unexpected(Skry::Error<E>{ {}, r.error });
        return Skry::idiom(r.value);
    }
    static Awaited failed(Skry::Failure f) { return std::unexpected(Skry::Error<E>{ f, {} }); }
};

// A coroutine's frame as a promise: one count for the promise, one for the coroutine.
template <class Self> class Frame {
public:
    bool settled() const { return bits_.load(std::memory_order_acquire) & settled_bit; }

    void then(Skry::Fn<void (*)(void *)> task, Skry::Queue where) {
        task_ = task;
        where_ = where;
        if (bits_.fetch_or(waiter_bit, std::memory_order_acq_rel) & settled_bit) run();
    }

    bool cancel() {
        uint32_t was = bits_.fetch_or(cancelled_bit, std::memory_order_acq_rel);
        bool runs = (was & settled_bit) && (was & waiter_bit);
        // It won't run now, so drop it
        if (!(was & settled_bit) && (was & waiter_bit)) task_.drop();
        unref();
        return runs;
    }

    void drop() { unref(); }

    std::suspend_never initial_suspend() noexcept { return {}; }

    // Settles it, then lets the coroutine go.
    struct Final {
        bool await_ready() noexcept { return false; }
        void await_suspend(std::coroutine_handle<Self> h) noexcept {
            Self &f = h.promise();
            f.settle();
            f.unref();
        }
        void await_resume() noexcept {}
    };

    Final final_suspend() noexcept { return {}; }
    void unhandled_exception() { failure_ = Skry::Failure::internal; }

protected:
    static constexpr uint32_t settled_bit = 1, waiter_bit = 2, cancelled_bit = 4;

    Skry::Failure failure_{};

private:
    void settle() {
        uint32_t was = bits_.fetch_or(settled_bit, std::memory_order_acq_rel);
        if ((was & waiter_bit) && !(was & cancelled_bit)) run();
    }

    void run() {
        // Posting only fails if memory's out, so run it here
        if (where_ && where_.post(task_)) return;
        task_();
        task_.drop();
    }

    void unref() {
        if (refs_.fetch_sub(1, std::memory_order_acq_rel) == 1) std::coroutine_handle<Self>::from_promise(static_cast<Self &>(*this)).destroy();
    }

    std::atomic<uint32_t> bits_{ 0 };
    std::atomic<uint32_t> refs_{ 2 };
    Skry::Fn<void (*)(void *)> task_{};
    Skry::Queue where_{};
};

template <class T> class PromiseFrame : public Frame<PromiseFrame<T>> {
public:
    Skry::Promise<T> get_return_object() { return Skry::Promise<T>::from(this); }
    void return_value(typename Shape<T>::Returned x) { value_ = Skry::abi<T>(std::move(x)); }

    Skry::Failure take(T *out) {
        if (!this->settled()) return Skry::Failure::invalid;
        if (this->failure_ != Skry::Failure{}) return this->failure_;
        *out = value_;
        return {};
    }

private:
    T value_{};
};

class DoneFrame : public Frame<DoneFrame> {
public:
    Skry::Done get_return_object() { return Skry::Done::from(this); }
    void return_void() {}

    Skry::Failure take() {
        if (!settled()) return Skry::Failure::invalid;
        return failure_;
    }
};

template <class T> struct PromiseAwaiter {
    Skry::Promise<T> p;
    bool await_ready() const { return !p || p.settled(); }
    void await_suspend(std::coroutine_handle<> h) const { p.then(resuming(h), Skry::Queue{}); }
    typename Shape<T>::Awaited await_resume() const {
        if (!p) return Shape<T>::failed(Skry::Failure::gone);
        T out{};
        auto taken = p.take(&out);
        p.drop();
        if (!taken) return Shape<T>::failed(taken.error());
        return Shape<T>::given(out);
    }
};

struct DoneAwaiter {
    Skry::Done d;
    bool await_ready() const { return !d || d.settled(); }
    void await_suspend(std::coroutine_handle<> h) const { d.then(resuming(h), Skry::Queue{}); }
    std::expected<void, Skry::Failure> await_resume() const {
        if (!d) return std::unexpected(Skry::Failure::gone);
        auto taken = d.take();
        d.drop();
        return taken;
    }
};

} // namespace detail

#endif

} // namespace skry_rt

namespace Skry {

#if defined(__cpp_impl_coroutine)

// Gives a `std::expected` of C++'s own types, and drops `p`.
template <class T> skry_rt::detail::PromiseAwaiter<T> operator co_await(Promise<T> p) { return { p }; }
inline skry_rt::detail::DoneAwaiter operator co_await(Done d) { return { d }; }

#endif

} // namespace Skry

#if defined(__cpp_impl_coroutine)

// A coroutine giving a `Skry::Promise` or `Skry::Done` is one, settled by `co_return`.
template <class T, class... A> struct std::coroutine_traits<Skry::Promise<T>, A...> {
    using promise_type = skry_rt::detail::PromiseFrame<T>;
};

template <class... A> struct std::coroutine_traits<Skry::Done, A...> {
    using promise_type = skry_rt::detail::DoneFrame;
};

#endif
