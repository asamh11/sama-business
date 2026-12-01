package com.example.calculator

import android.os.Bundle
import android.view.ViewGroup
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import java.math.BigDecimal
import java.math.RoundingMode

class MainActivity : AppCompatActivity() {

    private lateinit var display: TextView
    private lateinit var expression: TextView

    /** Current entry, always stored with ASCII digits and '.' as the decimal point. */
    private var input = "0"
    private var accumulator: BigDecimal? = null
    private var pendingOp: Char? = null
    private var startNewEntry = false
    private var showingError = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)

        display = findViewById(R.id.display)
        expression = findViewById(R.id.expression)

        bindButtons(findViewById(R.id.keypad))
        render()
    }

    /** Walks the keypad and attaches a click listener to every view that has a tag. */
    private fun bindButtons(group: ViewGroup) {
        for (i in 0 until group.childCount) {
            val child = group.getChildAt(i)
            if (child is ViewGroup) {
                bindButtons(child)
            } else {
                val key = (child.tag as? String)?.firstOrNull() ?: continue
                child.setOnClickListener { onKey(key) }
            }
        }
    }

    private fun onKey(key: Char) {
        when (key) {
            in '0'..'9' -> onDigit(key)
            '.' -> onDecimal()
            '+', '-', '*', '/' -> onOperator(key)
            '=' -> onEquals()
            'C' -> onClear()
        }
        render()
    }

    private fun onDigit(d: Char) {
        if (showingError) onClear()
        if (startNewEntry) {
            input = d.toString()
            startNewEntry = false
        } else if (input == "0") {
            input = d.toString()
        } else if (input.length < MAX_DIGITS) {
            input += d
        }
    }

    private fun onDecimal() {
        if (showingError) onClear()
        if (startNewEntry) {
            input = "0."
            startNewEntry = false
        } else if (!input.contains('.') && input.length < MAX_DIGITS) {
            input += "."
        }
    }

    private fun onOperator(op: Char) {
        if (showingError) return
        val current = BigDecimal(input)
        val acc = accumulator
        val pending = pendingOp
        if (acc != null && pending != null && !startNewEntry) {
            val result = compute(acc, pending, current) ?: return fail()
            accumulator = result
            input = format(result)
        } else if (acc == null || pending == null) {
            accumulator = current
        }
        pendingOp = op
        startNewEntry = true
    }

    private fun onEquals() {
        if (showingError) return
        val acc = accumulator
        val pending = pendingOp
        if (acc == null || pending == null || startNewEntry) return
        val result = compute(acc, pending, BigDecimal(input)) ?: return fail()
        input = format(result)
        accumulator = null
        pendingOp = null
        startNewEntry = true
    }

    private fun onClear() {
        input = "0"
        accumulator = null
        pendingOp = null
        startNewEntry = false
        showingError = false
    }

    private fun fail() {
        showingError = true
        accumulator = null
        pendingOp = null
        startNewEntry = true
    }

    /** Returns null on division by zero. */
    private fun compute(a: BigDecimal, op: Char, b: BigDecimal): BigDecimal? = when (op) {
        '+' -> a.add(b)
        '-' -> a.subtract(b)
        '*' -> a.multiply(b)
        '/' -> if (b.signum() == 0) null else a.divide(b, 10, RoundingMode.HALF_UP)
        else -> b
    }

    private fun format(value: BigDecimal): String {
        val stripped = value.stripTrailingZeros()
        return if (stripped.signum() == 0) "0" else stripped.toPlainString()
    }

    private fun render() {
        display.text = if (showingError) getString(R.string.error) else toArabic(input)
        val acc = accumulator
        val op = pendingOp
        expression.text = if (acc != null && op != null) {
            "${toArabic(format(acc))} ${opSymbol(op)}"
        } else {
            ""
        }
    }

    private fun opSymbol(op: Char): String = when (op) {
        '+' -> getString(R.string.op_add)
        '-' -> getString(R.string.op_subtract)
        '*' -> getString(R.string.op_multiply)
        '/' -> getString(R.string.op_divide)
        else -> ""
    }

    /** Converts ASCII digits and '.' to Arabic-Indic digits and the Arabic decimal separator. */
    private fun toArabic(s: String): String = buildString {
        for (c in s) {
            append(
                when (c) {
                    in '0'..'9' -> '\u0660' + (c - '0')
                    '.' -> '\u066B'
                    else -> c
                }
            )
        }
    }

    private companion object {
        const val MAX_DIGITS = 15
    }
}
