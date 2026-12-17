// skry_rt for C++20: make promises, `co_await` them, and use owners.

#pragma once

#include <atomic>
#include <string_view>

#include "skryrt.hpp"

// Only if the compiler has coroutines
#if defined(__cpp_impl_coroutine)
#  include <coroutine>
#endif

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
    rt.explain(Skry::String::from(name), Skry::String::from(message));
}

// Why error `name` happened, or empty. Lasts until the next call.
inline std::string_view explanation(SkryRt::Runtime rt, std::string_view name) {
    return rt.explanation(Skry::String::from(name)).view();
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

// An awaited promise's value, or why it has none.
template <class T> struct Taken {
    Skry::Failure failure;
    T value;
    bool ok() const { return static_cast<int32_t>(failure) == 0; }
};

template <> struct Taken<void> {
    Skry::Failure failure;
    bool ok() const { return static_cast<int32_t>(failure) == 0; }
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

} // namespace detail

// `co_await wait(p)` gives a `Taken` and drops `p`.
template <class P> class Awaiter;

template <class T> class Awaiter<Skry::Promise<T>> {
public:
    explicit Awaiter(Skry::Promise<T> p) : p_(p) {}
    bool await_ready() const { return p_.settled(); }
    void await_suspend(std::coroutine_handle<> h) const { p_.then(detail::resuming(h), Skry::Queue{}); }
    Taken<T> await_resume() const {
        Taken<T> t{};
        t.failure = p_.take(&t.value);
        p_.drop();
        return t;
    }

private:
    Skry::Promise<T> p_;
};

template <> class Awaiter<Skry::Done> {
public:
    explicit Awaiter(Skry::Done d) : d_(d) {}
    bool await_ready() const { return d_.settled(); }
    void await_suspend(std::coroutine_handle<> h) const { d_.then(detail::resuming(h), Skry::Queue{}); }
    Taken<void> await_resume() const {
        Taken<void> t{ d_.take() };
        d_.drop();
        return t;
    }

private:
    Skry::Done d_;
};

template <class P> Awaiter<P> wait(P p) { return Awaiter<P>(p); }

#endif

} // namespace skry_rt
