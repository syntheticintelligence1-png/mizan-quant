"""Raw output units throughout. Rational prices are output per gross input."""
from fractions import Fraction
from math import isqrt


def intercept(a, b, h):
    """Floor of max_{t>=0} a*t/(b+t)-h*t; F'(0) must exceed h."""
    if min(a, b, h) <= 0:
        raise ValueError("positive curve and comparison rate required")
    a, c = Fraction(a), Fraction(b)*h
    if a <= c:
        return 0
    # Form a=A/D and b*h=C/D. Moving the ceiling inside is exact since
    # the target is the largest integer n with A+C-nD >= sqrt(4AC).
    A = a.numerator*c.denominator
    C = c.numerator*a.denominator
    D = a.denominator*c.denominator
    return (A+C-1-isqrt(4*A*C-1))//D


def local(edge, amount):
    """The same intercept at h=F'(amount), with no radical."""
    if type(amount) is not int or amount <= 0:
        raise ValueError("positive integer input required")
    return int(edge.a * amount**2 / (edge.b+amount)**2)


def collectible(edge, output):
    """Replace the continuous F(t) by actual rounded output before squaring."""
    if type(output) is not int or output <= 0:
        raise ValueError("positive raw output required")
    return int(output**2 / edge.a)
